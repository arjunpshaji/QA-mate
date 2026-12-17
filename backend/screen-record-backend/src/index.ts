export interface Env {
	RECORDING_META: KVNamespace;
	screen_recordings: R2Bucket;
}

interface RecordingMarker {
	timestampMs: number;
	label: string;
}

interface RecordingMetadata {
	id: string;
	status: "pending" | "ready" | "error";
	createdAt: string;
	expiresAt: string;
	videoSize?: number;
	thumbSize?: number;
	contentType?: string;
	title: string;
	uploadToken?: string;
	manageToken?: string;
	accessMode?: "anyone" | "passcode";
	passcodeHash?: string;
	markers?: RecordingMarker[];
}

const MAX_UPLOAD_BYTES = 95 * 1024 * 1024; // 95 MB guard inside Workers 100 MB limit
const MAX_EXPIRY_DAYS = 30;
const ALLOWED_VIDEO_TYPES = new Set(["video/mp4", "video/quicktime"]);
const ALLOWED_THUMB_TYPES = new Set(["image/jpeg", "image/png", "image/webp"]);

const CORS_HEADERS: Record<string, string> = {
	"Access-Control-Allow-Origin": "*",
	"Access-Control-Allow-Methods": "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS",
	"Access-Control-Allow-Headers":
		"Content-Type, Content-Length, Range, Authorization, X-Requested-With, X-Upload-Token, X-Manage-Token, X-Passcode",
	"Access-Control-Expose-Headers": "Content-Range, Content-Length, Accept-Ranges, Content-Type, ETag",
};

function jsonResponse(data: unknown, status = 200): Response {
	return new Response(JSON.stringify(data), {
		status,
		headers: {
			"Content-Type": "application/json",
			"X-Content-Type-Options": "nosniff",
			...CORS_HEADERS,
		},
	});
}

function generateSecureId(): string {
	const bytes = new Uint8Array(16);
	crypto.getRandomValues(bytes);
	let binary = "";
	for (const b of bytes) {
		binary += String.fromCharCode(b);
	}
	return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

async function sha256Hex(input: string): Promise<string> {
	const data = new TextEncoder().encode(input);
	const digest = await crypto.subtle.digest("SHA-256", data);
	return Array.from(new Uint8Array(digest))
		.map((b) => b.toString(16).padStart(2, "0"))
		.join("");
}

function clampExpiryDays(raw: unknown): number {
	const parsed = typeof raw === "number" && Number.isFinite(raw) ? Math.round(raw) : MAX_EXPIRY_DAYS;
	return Math.min(Math.max(parsed, 1), MAX_EXPIRY_DAYS);
}

function sanitizeMarkers(raw: unknown): RecordingMarker[] {
	if (!Array.isArray(raw)) return [];
	return raw
		.slice(0, 50)
		.filter((m): m is Record<string, unknown> => typeof m === "object" && m !== null)
		.map((m) => ({
			timestampMs: typeof m.timestampMs === "number" && m.timestampMs >= 0 ? Math.floor(m.timestampMs) : 0,
			label: typeof m.label === "string" && m.label.trim().length > 0 ? m.label.trim().slice(0, 80) : "Moment",
		}));
}

function isRecordExpired(meta: RecordingMetadata | null): boolean {
	if (!meta?.expiresAt) return false;
	return Date.now() > Date.parse(meta.expiresAt);
}

function kvExpirationEpoch(expiresAtIso: string): number {
	return Math.floor(new Date(expiresAtIso).getTime() / 1000);
}

function sanitizePublicMeta(meta: RecordingMetadata): Record<string, unknown> {
	return {
		id: meta.id,
		status: meta.status,
		createdAt: meta.createdAt,
		expiresAt: meta.expiresAt,
		videoSize: meta.videoSize,
		thumbSize: meta.thumbSize,
		contentType: meta.contentType,
		title: meta.title,
		accessMode: meta.accessMode ?? "anyone",
		markers: meta.markers ?? [],
	};
}

export default {
	async fetch(request: Request, env: Env, ctx: ExecutionContext): Promise<Response> {
		const url = new URL(request.url);
		const origin = url.origin;
		const path = url.pathname;
		const method = request.method.toUpperCase();

		if (method === "OPTIONS") {
			return new Response(null, {
				status: 204,
				headers: CORS_HEADERS,
			});
		}

		try {
			const isPaused = (await env.RECORDING_META.get("CONFIG:PAUSED")) === "true";

			// Health check
			if ((path === "/" || path === "/health" || path === "/status") && method === "GET") {
				return jsonResponse(
					{
						status: isPaused ? "maintenance" : "ok",
						service: "QA Mate Screen Recording Backend",
						version: "1.1.0",
						r2Bucket: "screen-recordings",
						paused: isPaused,
						maxUploadBytes: MAX_UPLOAD_BYTES,
					},
					isPaused ? 503 : 200
				);
			}

			// Enforce maintenance pause on both upload init and PUT uploads
			if (isPaused && (method === "POST" || method === "PUT")) {
				return jsonResponse(
					{
						error: "Cloud recording service is temporarily paused or at billing quota.",
						isServerDown: true,
						status: 503,
					},
					503
				);
			}

			// 1. Initialize Upload: POST /api/upload/init or POST /api/upload or POST /upload
			if ((path === "/api/upload/init" || path === "/api/upload" || path === "/upload") && method === "POST") {
				let body: Record<string, any> = {};
				try {
					const parsed = await request.json();
					if (parsed && typeof parsed === "object") {
						body = parsed as Record<string, any>;
					}
				} catch {
					// Fallback to defaults if body is not valid JSON
				}

				const declaredSize = typeof body?.video?.fileSize === "number" ? body.video.fileSize : 0;
				if (declaredSize > MAX_UPLOAD_BYTES) {
					return jsonResponse(
						{
							error: `Video size exceeds ${MAX_UPLOAD_BYTES} byte limit.`,
							maxUploadBytes: MAX_UPLOAD_BYTES,
						},
						413
					);
				}

				const uploadId = generateSecureId();
				const uploadToken = generateSecureId();
				const manageToken = generateSecureId();
				const now = new Date();
				const expiryDays = clampExpiryDays(body?.expiresInDays);
				const expiresAt = new Date(now.getTime() + expiryDays * 24 * 60 * 60 * 1000).toISOString();

				const rawTitle = typeof body?.title === "string" && body.title.trim().length > 0
					? body.title.trim().slice(0, 140)
					: `Recording ${now.toLocaleDateString()}`;

				const accessMode = body?.accessMode === "passcode" && typeof body?.passcode === "string" && body.passcode.trim().length > 0
					? "passcode"
					: "anyone";
				const passcodeHash = accessMode === "passcode" ? await sha256Hex(body.passcode.trim()) : undefined;

				const meta: RecordingMetadata = {
					id: uploadId,
					status: "pending",
					createdAt: now.toISOString(),
					expiresAt,
					videoSize: declaredSize || undefined,
					thumbSize: typeof body?.thumbnail?.fileSize === "number" ? body.thumbnail.fileSize : undefined,
					contentType: "video/mp4",
					title: rawTitle,
					uploadToken,
					manageToken,
					accessMode,
					passcodeHash,
					markers: sanitizeMarkers(body?.markers),
				};

				await env.RECORDING_META.put(`meta:${uploadId}`, JSON.stringify(meta), {
					expirationTtl: expiryDays * 24 * 60 * 60,
				});

				return jsonResponse(
					{
						uploadId,
						uploadToken,
						manageToken,
						videoUploadUrl: `${origin}/api/upload/${uploadId}/video`,
						thumbnailUploadUrl: `${origin}/api/upload/${uploadId}/thumbnail`,
						playerUrl: `${origin}/r/${uploadId}`,
						streamUrl: `${origin}/stream/${uploadId}`,
						thumbnailUrl: `${origin}/thumbnail/${uploadId}`,
						expiresAt,
					},
					201
				);
			}

			// 2. Upload Video Binary: PUT /api/upload/:id/video
			const videoUploadMatch = path.match(/^\/api\/upload\/([a-zA-Z0-9_-]+)\/video$/);
			if (videoUploadMatch && method === "PUT") {
				const uploadId = videoUploadMatch[1];
				if (!request.body) {
					return jsonResponse({ error: "Missing request body" }, 400);
				}

				const existingRaw = await env.RECORDING_META.get(`meta:${uploadId}`);
				if (!existingRaw) {
					return jsonResponse({ error: "Upload session not found or expired" }, 404);
				}
				const meta: RecordingMetadata = JSON.parse(existingRaw);
				if (meta.status !== "pending") {
					return jsonResponse({ error: "Upload session is already finalized" }, 409);
				}

				const suppliedToken = request.headers.get("x-upload-token");
				if (!meta.uploadToken || suppliedToken !== meta.uploadToken) {
					return jsonResponse({ error: "Unauthorized upload token" }, 401);
				}

				const rawContentType = (request.headers.get("content-type") || "video/mp4").split(";")[0].trim().toLowerCase();
				if (!ALLOWED_VIDEO_TYPES.has(rawContentType)) {
					return jsonResponse({ error: "Unsupported video Content-Type" }, 415);
				}

				const contentLengthHeader = request.headers.get("content-length");
				if (contentLengthHeader) {
					const len = Number(contentLengthHeader);
					if (Number.isFinite(len) && len > MAX_UPLOAD_BYTES) {
						return jsonResponse({ error: "Payload exceeds 95 MB upload limit" }, 413);
					}
				}

				await env.screen_recordings.put(`videos/${uploadId}.mp4`, request.body, {
					httpMetadata: {
						contentType: "video/mp4",
					},
					customMetadata: {
						uploadId,
						uploadedAt: new Date().toISOString(),
					},
				});

				meta.status = "ready";
				meta.contentType = "video/mp4";
				await env.RECORDING_META.put(`meta:${uploadId}`, JSON.stringify(meta), {
					expiration: kvExpirationEpoch(meta.expiresAt),
				});

				return jsonResponse({
					success: true,
					uploadId,
					playerUrl: `${origin}/r/${uploadId}`,
					streamUrl: `${origin}/stream/${uploadId}`,
				});
			}

			// 3. Upload Thumbnail Binary: PUT /api/upload/:id/thumbnail
			const thumbUploadMatch = path.match(/^\/api\/upload\/([a-zA-Z0-9_-]+)\/thumbnail$/);
			if (thumbUploadMatch && method === "PUT") {
				const uploadId = thumbUploadMatch[1];
				if (!request.body) {
					return jsonResponse({ error: "Missing request body" }, 400);
				}

				const existingRaw = await env.RECORDING_META.get(`meta:${uploadId}`);
				if (!existingRaw) {
					return jsonResponse({ error: "Upload session not found or expired" }, 404);
				}
				const meta: RecordingMetadata = JSON.parse(existingRaw);
				const suppliedToken = request.headers.get("x-upload-token");
				if (!meta.uploadToken || suppliedToken !== meta.uploadToken) {
					return jsonResponse({ error: "Unauthorized upload token" }, 401);
				}

				const rawContentType = (request.headers.get("content-type") || "image/jpeg").split(";")[0].trim().toLowerCase();
				if (!ALLOWED_THUMB_TYPES.has(rawContentType)) {
					return jsonResponse({ error: "Unsupported thumbnail Content-Type" }, 415);
				}

				await env.screen_recordings.put(`thumbnails/${uploadId}.jpg`, request.body, {
					httpMetadata: { contentType: "image/jpeg" },
					customMetadata: { uploadId },
				});

				return jsonResponse({ success: true, uploadId });
			}

			// 4. Video Stream with HTTP Range Requests & 304 ETag caching: GET/HEAD /stream/:id
			const streamMatch = path.match(/^\/stream\/([a-zA-Z0-9_-]+)(?:\.mp4)?$/);
			if (streamMatch && (method === "GET" || method === "HEAD")) {
				const uploadId = streamMatch[1];

				const metaRaw = await env.RECORDING_META.get(`meta:${uploadId}`);
				if (metaRaw) {
					const meta: RecordingMetadata = JSON.parse(metaRaw);
					if (isRecordExpired(meta)) {
						ctx.waitUntil(cleanupRecordingAssets(env, uploadId));
						return new Response("Recording expired", { status: 410, headers: CORS_HEADERS });
					}
					if (meta.accessMode === "passcode" && meta.passcodeHash) {
						const suppliedCode = url.searchParams.get("code") || request.headers.get("x-passcode") || "";
						const suppliedHash = suppliedCode ? await sha256Hex(suppliedCode) : "";
						if (suppliedHash !== meta.passcodeHash) {
							return new Response("Passcode required", { status: 403, headers: CORS_HEADERS });
						}
					}
				}

				const rangeHeader = request.headers.get("range");
				const object = await env.screen_recordings.get(`videos/${uploadId}.mp4`, {
					range: rangeHeader ? request.headers : undefined,
					onlyIf: request.headers,
				});

				if (!object) {
					return new Response("Video recording not found", {
						status: 404,
						headers: CORS_HEADERS,
					});
				}

				const headers = new Headers();
				headers.set("Content-Type", "video/mp4");
				headers.set("X-Content-Type-Options", "nosniff");
				headers.set("Content-Security-Policy", "default-src 'none'; sandbox");
				headers.set("etag", object.httpEtag);
				headers.set("Accept-Ranges", "bytes");
				for (const [k, v] of Object.entries(CORS_HEADERS)) {
					headers.set(k, v);
				}
				headers.set("Cache-Control", "private, max-age=3600");

				// If onlyIf precondition (e.g. If-None-Match) matched, R2 returns object without body -> 304 Not Modified
				if (!("body" in object)) {
					return new Response(null, { status: 304, headers });
				}

				// Handle 206 Partial Content if Range was requested
				if (rangeHeader && object.range) {
					const r = object.range as { offset?: number; length?: number; suffix?: number };
					const total = object.size;
					let start: number;
					let length: number;
					if (typeof r.suffix === "number") {
						length = Math.min(r.suffix, total);
						start = Math.max(total - length, 0);
					} else {
						start = r.offset ?? 0;
						length = r.length ?? total - start;
					}
					const end = Math.max(start + length - 1, start);
					headers.set("Content-Range", `bytes ${start}-${end}/${total}`);
					headers.set("Content-Length", length.toString());

					return new Response(method === "HEAD" ? null : object.body, {
						status: 206,
						headers,
					});
				}

				headers.set("Content-Length", object.size.toString());
				return new Response(method === "HEAD" ? null : object.body, {
					status: 200,
					headers,
				});
			}

			// 5. Get Thumbnail: GET /thumbnail/:id
			const thumbMatch = path.match(/^\/thumbnail\/([a-zA-Z0-9_-]+)(?:\.jpg)?$/);
			if (thumbMatch && method === "GET") {
				const uploadId = thumbMatch[1];
				const object = await env.screen_recordings.get(`thumbnails/${uploadId}.jpg`, {
					onlyIf: request.headers,
				});

				if (!object) {
					return new Response("Thumbnail not found", {
						status: 404,
						headers: CORS_HEADERS,
					});
				}

				const headers = new Headers();
				headers.set("Content-Type", "image/jpeg");
				headers.set("X-Content-Type-Options", "nosniff");
				headers.set("Content-Security-Policy", "default-src 'none'; sandbox");
				headers.set("etag", object.httpEtag);
				for (const [k, v] of Object.entries(CORS_HEADERS)) {
					headers.set(k, v);
				}
				headers.set("Cache-Control", "public, max-age=2592000, immutable");

				if (!("body" in object)) {
					return new Response(null, { status: 304, headers });
				}

				return new Response(object.body, { status: 200, headers });
			}

			// 6. Get / Update / Delete Recording Metadata: /api/recordings/:id
			const metaMatch = path.match(/^\/api\/recordings\/([a-zA-Z0-9_-]+)$/);
			if (metaMatch) {
				const uploadId = metaMatch[1];

				if (method === "GET") {
					const raw = await env.RECORDING_META.get(`meta:${uploadId}`);
					if (!raw) {
						return jsonResponse({ error: "Recording not found" }, 404);
					}
					const meta: RecordingMetadata = JSON.parse(raw);
					if (isRecordExpired(meta)) {
						ctx.waitUntil(cleanupRecordingAssets(env, uploadId));
						return jsonResponse({ error: "Recording expired" }, 410);
					}
					return jsonResponse(sanitizePublicMeta(meta));
				}

				if (method === "DELETE") {
					const raw = await env.RECORDING_META.get(`meta:${uploadId}`);
					if (!raw) {
						return jsonResponse({ error: "Recording not found" }, 404);
					}
					const meta: RecordingMetadata = JSON.parse(raw);
					const suppliedManageToken = request.headers.get("x-manage-token");
					if (!meta.manageToken || suppliedManageToken !== meta.manageToken) {
						return jsonResponse({ error: "Unauthorized manage token" }, 401);
					}
					await cleanupRecordingAssets(env, uploadId);
					return jsonResponse({ success: true, deleted: uploadId });
				}

				if (method === "PATCH") {
					const raw = await env.RECORDING_META.get(`meta:${uploadId}`);
					if (!raw) {
						return jsonResponse({ error: "Recording not found" }, 404);
					}
					const meta: RecordingMetadata = JSON.parse(raw);
					const suppliedManageToken = request.headers.get("x-manage-token");
					if (!meta.manageToken || suppliedManageToken !== meta.manageToken) {
						return jsonResponse({ error: "Unauthorized manage token" }, 401);
					}
					let body: Record<string, any> = {};
					try {
						body = (await request.json()) as Record<string, any>;
					} catch {
						return jsonResponse({ error: "Invalid JSON body" }, 400);
					}

					if (typeof body.expiresInDays === "number") {
						const days = clampExpiryDays(body.expiresInDays);
						meta.expiresAt = new Date(Date.now() + days * 24 * 60 * 60 * 1000).toISOString();
					}
					if (body.accessMode === "anyone") {
						meta.accessMode = "anyone";
						meta.passcodeHash = undefined;
					} else if (
						body.accessMode === "passcode" &&
						typeof body.passcode === "string" &&
						body.passcode.trim().length > 0
					) {
						meta.accessMode = "passcode";
						meta.passcodeHash = await sha256Hex(body.passcode.trim());
					}

					await env.RECORDING_META.put(`meta:${uploadId}`, JSON.stringify(meta), {
						expiration: kvExpirationEpoch(meta.expiresAt),
					});
					return jsonResponse({ success: true, ...sanitizePublicMeta(meta) });
				}
			}

			// 7. Web Video Player Page: GET /r/:id or GET /watch/:id
			const playerMatch = path.match(/^\/(?:r|watch)\/([a-zA-Z0-9_-]+)$/);
			if (playerMatch && method === "GET") {
				const uploadId = playerMatch[1];

				if (isPaused) {
					return new Response(
						renderMaintenanceHtml(
							"Service Temporarily Paused",
							"Our cloud video streaming is temporarily paused or at its monthly billing quota. Please check back later."
						),
						{
							status: 503,
							headers: { "Content-Type": "text/html; charset=utf-8" },
						}
					);
				}

				const raw = await env.RECORDING_META.get(`meta:${uploadId}`);
				let meta: RecordingMetadata | null = null;
				if (raw) {
					meta = JSON.parse(raw) as RecordingMetadata;
					if (isRecordExpired(meta)) {
						ctx.waitUntil(cleanupRecordingAssets(env, uploadId));
						return new Response(
							renderMaintenanceHtml(
								"Recording Expired",
								"This share link has expired and its media has been removed."
							),
							{
								status: 410,
								headers: { "Content-Type": "text/html; charset=utf-8" },
							}
						);
					}
				}

				const videoHead = await env.screen_recordings.head(`videos/${uploadId}.mp4`);
				if (!videoHead) {
					return new Response(
						renderMaintenanceHtml(
							"Recording Unavailable",
							"This video could not be found or has expired. If this was recorded recently in QA Mate, it is stored locally on the recorder's device."
						),
						{
							status: 404,
							headers: { "Content-Type": "text/html; charset=utf-8" },
						}
					);
				}

				// Passcode protection gate
				const codeParam = url.searchParams.get("code") || "";
				if (meta?.accessMode === "passcode" && meta.passcodeHash) {
					const codeHash = codeParam ? await sha256Hex(codeParam) : "";
					if (codeHash !== meta.passcodeHash) {
						return new Response(
							renderPasscodeHtml(meta.title, Boolean(codeParam)),
							{
								status: 403,
								headers: { "Content-Type": "text/html; charset=utf-8" },
							}
						);
					}
				}

				const title = typeof meta?.title === "string" ? meta.title : "Screen Recording";
				const createdAt = meta?.createdAt
					? new Date(meta.createdAt).toLocaleDateString(undefined, { dateStyle: "medium" })
					: "";
				const markers = Array.isArray(meta?.markers) ? meta.markers : [];
				const codeQuery = codeParam ? `?code=${encodeURIComponent(codeParam)}` : "";
				const streamUrl = `${origin}/stream/${uploadId}${codeQuery}`;
				const thumbUrl = `${origin}/thumbnail/${uploadId}`;
				const shareUrl = `${origin}/r/${uploadId}`;

				const markersHtml = markers.length > 0
					? `<section class="markers-card">
      <h2>Flagged Moments (${markers.length})</h2>
      <div class="marker-list">
        ${markers
					.map((m) => {
						const sec = Math.floor(m.timestampMs / 1000);
						const mm = String(Math.floor(sec / 60)).padStart(2, "0");
						const ss = String(sec % 60).padStart(2, "0");
						return `<button type="button" class="marker-chip" onclick="jumpToMs(${m.timestampMs})"><span class="marker-time">${mm}:${ss}</span><span>${escapeHtml(m.label)}</span></button>`;
					})
					.join("")}
      </div>
    </section>`
					: "";

				const html = `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>${escapeHtml(title)} - QA Mate</title>
  <meta property="og:type" content="video.other">
  <meta property="og:title" content="${escapeHtml(title)}">
  <meta property="og:description" content="Watch screen recording recorded with QA Mate">
  <meta property="og:video" content="${streamUrl}">
  <meta property="og:video:type" content="video/mp4">
  <meta property="og:image" content="${thumbUrl}">
  <meta property="og:url" content="${shareUrl}">
  <meta name="twitter:card" content="player">
  <meta name="twitter:title" content="${escapeHtml(title)}">
  <meta name="twitter:description" content="Watch screen recording recorded with QA Mate">
  <meta name="twitter:image" content="${thumbUrl}">
  <meta name="twitter:player" content="${shareUrl}">
  <meta name="twitter:player:width" content="1280">
  <meta name="twitter:player:height" content="720">
  <style>
    :root {
      --bg: #090B10;
      --card-bg: #141721;
      --card-border: #1E2333;
      --primary: #6366F1;
      --primary-hover: #4F46E5;
      --text: #F8FAFC;
      --text-muted: #94A3B8;
      --accent: #06B6D4;
    }
    * { box-sizing: border-box; margin: 0; padding: 0; }
    body {
      background-color: var(--bg);
      color: var(--text);
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
      min-height: 100vh;
      display: flex;
      flex-direction: column;
    }
    header {
      padding: 18px 28px;
      display: flex;
      align-items: center;
      justify-content: space-between;
      border-bottom: 1px solid var(--card-border);
      background: rgba(14, 18, 27, 0.85);
    }
    .brand {
      display: flex;
      align-items: center;
      gap: 10px;
      text-decoration: none;
      color: white;
      font-weight: 700;
      font-size: 1.15rem;
    }
    .brand-icon {
      width: 32px;
      height: 32px;
      background: linear-gradient(135deg, #6366F1, #8B5CF6);
      border-radius: 8px;
      display: flex;
      align-items: center;
      justify-content: center;
    }
    .brand-icon svg { width: 18px; height: 18px; fill: white; }
    main {
      flex: 1;
      max-width: 1100px;
      margin: 0 auto;
      width: 100%;
      padding: 32px 20px;
      display: flex;
      flex-direction: column;
      gap: 20px;
    }
    .video-wrapper {
      background: #000;
      border-radius: 16px;
      overflow: hidden;
      box-shadow: 0 20px 40px -15px rgba(0, 0, 0, 0.7), 0 0 0 1px var(--card-border);
      aspect-ratio: 16 / 9;
      display: flex;
      align-items: center;
      justify-content: center;
    }
    video { width: 100%; height: 100%; object-fit: contain; outline: none; }
    .meta-card, .markers-card {
      background: var(--card-bg);
      border: 1px solid var(--card-border);
      border-radius: 16px;
      padding: 20px 24px;
    }
    .meta-card {
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      justify-content: space-between;
      gap: 16px;
    }
    .meta-info h1 { font-size: 1.35rem; font-weight: 700; margin-bottom: 6px; }
    .meta-info p { font-size: 0.9rem; color: var(--text-muted); }
    .action-group { display: flex; flex-wrap: wrap; align-items: center; gap: 10px; }
    .speed-group { display: inline-flex; background: #0D1018; padding: 3px; border-radius: 10px; border: 1px solid var(--card-border); }
    .speed-btn {
      background: transparent;
      color: var(--text-muted);
      border: none;
      padding: 6px 10px;
      border-radius: 7px;
      font-size: 0.8rem;
      font-weight: 600;
      cursor: pointer;
    }
    .speed-btn.active { background: var(--primary); color: white; }
    .btn {
      display: inline-flex;
      align-items: center;
      gap: 8px;
      padding: 10px 16px;
      border-radius: 10px;
      font-size: 0.9rem;
      font-weight: 600;
      cursor: pointer;
      text-decoration: none;
      border: none;
    }
    .btn-primary { background: var(--primary); color: white; }
    .btn-primary:hover { background: var(--primary-hover); }
    .btn-secondary { background: #1E2333; color: var(--text); border: 1px solid rgba(255,255,255,0.1); }
    .markers-card h2 { font-size: 0.95rem; font-weight: 700; color: var(--text-muted); margin-bottom: 12px; }
    .marker-list { display: flex; flex-wrap: wrap; gap: 10px; }
    .marker-chip {
      display: inline-flex;
      align-items: center;
      gap: 8px;
      background: #1E2333;
      border: 1px solid rgba(6, 182, 212, 0.35);
      color: var(--text);
      border-radius: 10px;
      padding: 8px 12px;
      font-size: 0.85rem;
      font-weight: 600;
      cursor: pointer;
    }
    .marker-time { color: var(--accent); font-family: monospace; font-weight: 700; }
    .toast {
      position: fixed; bottom: 24px; right: 24px;
      background: #10B981; color: white; padding: 12px 20px; border-radius: 10px;
      font-weight: 600; font-size: 0.9rem; display: none; z-index: 100;
    }
  </style>
</head>
<body>
  <header>
    <a href="#" class="brand">
      <div class="brand-icon">
        <svg viewBox="0 0 24 24"><path d="M12 2C6.48 2 2 6.48 2 12s4.48 10 10 10 10-4.48 10-10S17.52 2 12 2zm-2 14.5v-9l6 4.5-6 4.5z"/></svg>
      </div>
      <span>QA Mate</span>
    </a>
    <div style="font-size: 0.85rem; color: var(--text-muted);">Cloudflare R2 Streaming</div>
  </header>

  <main>
    <div class="video-wrapper">
      <video id="player" controls autoplay playsinline preload="metadata" poster="${thumbUrl}">
        <source src="${streamUrl}" type="video/mp4">
        Your browser does not support the video tag.
      </video>
    </div>

    ${markersHtml}

    <div class="meta-card">
      <div class="meta-info">
        <h1>${escapeHtml(title)}</h1>
        <p>${createdAt ? `Recorded on ${escapeHtml(createdAt)} • ` : ""}Hosted on Cloudflare R2</p>
      </div>

      <div class="action-group">
        <div class="speed-group" aria-label="Playback speed">
          <button type="button" class="speed-btn" onclick="setSpeed(0.5, this)">0.5x</button>
          <button type="button" class="speed-btn active" onclick="setSpeed(1, this)">1x</button>
          <button type="button" class="speed-btn" onclick="setSpeed(1.2, this)">1.2x</button>
          <button type="button" class="speed-btn" onclick="setSpeed(1.5, this)">1.5x</button>
          <button type="button" class="speed-btn" onclick="setSpeed(2, this)">2x</button>
        </div>
        <button class="btn btn-secondary" id="copyBtn" onclick="copyLink()">
          <span id="copyText">Copy Link</span>
        </button>
        <a class="btn btn-primary" href="${streamUrl}" download="${uploadId}.mp4">Download</a>
      </div>
    </div>
  </main>

  <div id="toast" class="toast">Link copied to clipboard!</div>

  <script>
    function setSpeed(rate, btn) {
      const v = document.getElementById('player');
      if (v) v.playbackRate = rate;
      document.querySelectorAll('.speed-btn').forEach(b => b.classList.remove('active'));
      if (btn) btn.classList.add('active');
    }
    function jumpToMs(ms) {
      const v = document.getElementById('player');
      if (v) {
        v.currentTime = ms / 1000;
        v.play().catch(() => {});
      }
    }
    function copyLink() {
      navigator.clipboard.writeText(window.location.href).then(() => {
        const toast = document.getElementById('toast');
        toast.style.display = 'block';
        document.getElementById('copyText').innerText = 'Copied!';
        setTimeout(() => {
          toast.style.display = 'none';
          document.getElementById('copyText').innerText = 'Copy Link';
        }, 2500);
      });
    }
  </script>
</body>
</html>`;

				return new Response(html, {
					status: 200,
					headers: {
						"Content-Type": "text/html; charset=utf-8",
					},
				});
			}

			return jsonResponse({ error: "Not Found", path }, 404);
		} catch (err: any) {
			return jsonResponse({ error: err?.message || "Internal server error" }, 500);
		}
	},
} satisfies ExportedHandler<Env>;

async function cleanupRecordingAssets(env: Env, uploadId: string): Promise<void> {
	await Promise.allSettled([
		env.screen_recordings.delete(`videos/${uploadId}.mp4`),
		env.screen_recordings.delete(`thumbnails/${uploadId}.jpg`),
		env.RECORDING_META.delete(`meta:${uploadId}`),
	]);
}

function escapeHtml(str: string): string {
	return String(str)
		.replace(/&/g, "&amp;")
		.replace(/</g, "&lt;")
		.replace(/>/g, "&gt;")
		.replace(/"/g, "&quot;")
		.replace(/'/g, "&#039;");
}

function renderPasscodeHtml(title: string, invalidAttempt: boolean): string {
	return `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>${escapeHtml(title)} - Protected Recording</title>
  <style>
    body { background:#090B10; color:#F8FAFC; font-family:-apple-system,BlinkMacSystemFont,sans-serif; min-height:100vh; display:flex; align-items:center; justify-content:center; padding:24px; }
    .card { background:#141721; border:1px solid #1E2333; border-radius:20px; padding:32px; max-width:400px; width:100%; text-align:center; }
    h1 { font-size:1.2rem; margin-bottom:8px; }
    p { font-size:0.9rem; color:#94A3B8; margin-bottom:20px; }
    .err { color:#F87171; font-size:0.85rem; margin-bottom:12px; }
    input { width:100%; padding:12px 14px; border-radius:10px; border:1px solid #2A3248; background:#090B10; color:white; font-size:1rem; margin-bottom:12px; }
    button { width:100%; padding:12px; border-radius:10px; border:none; background:#6366F1; color:white; font-weight:700; cursor:pointer; }
  </style>
</head>
<body>
  <form class="card" method="GET">
    <h1>${escapeHtml(title)}</h1>
    <p>Enter the passcode to view this QA Mate recording.</p>
    ${invalidAttempt ? '<div class="err">Incorrect passcode. Please try again.</div>' : ""}
    <input type="password" name="code" placeholder="Enter passcode" required autofocus />
    <button type="submit">Unlock Recording</button>
  </form>
</body>
</html>`;
}

function renderMaintenanceHtml(title: string, message: string): string {
	return `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>${escapeHtml(title)} - QA Mate</title>
  <style>
    :root { --bg:#090B10; --card-bg:#141721; --card-border:#1E2333; --warning:#F59E0B; --text:#F8FAFC; --text-muted:#94A3B8; }
    * { box-sizing:border-box; margin:0; padding:0; }
    body { background-color:var(--bg); color:var(--text); font-family:-apple-system,BlinkMacSystemFont,sans-serif; min-height:100vh; display:flex; align-items:center; justify-content:center; padding:24px; }
    .card { background:var(--card-bg); border:1px solid var(--card-border); border-radius:20px; padding:40px 32px; max-width:480px; width:100%; text-align:center; }
    h1 { font-size:1.35rem; font-weight:700; margin-bottom:10px; }
    p { font-size:0.95rem; color:var(--text-muted); line-height:1.5; margin-bottom:24px; }
    .badge { display:inline-block; padding:4px 12px; background:rgba(245,158,11,0.15); border:1px solid rgba(245,158,11,0.3); border-radius:12px; color:var(--warning); font-size:0.8rem; font-weight:700; margin-bottom:16px; }
    .btn { display:inline-block; padding:11px 22px; background:#1E2333; color:var(--text); border:1px solid rgba(255,255,255,0.1); border-radius:10px; font-weight:600; text-decoration:none; }
  </style>
</head>
<body>
  <div class="card">
    <div class="badge">Cloudflare R2 Notice</div>
    <h1>${escapeHtml(title)}</h1>
    <p>${escapeHtml(message)}</p>
    <a href="javascript:location.reload()" class="btn">Refresh Page</a>
  </div>
</body>
</html>`;
}
