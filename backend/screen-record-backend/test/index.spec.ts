import {
	env,
	createExecutionContext,
	waitOnExecutionContext,
} from "cloudflare:test";
import { describe, it, expect } from "vitest";
import worker from "../src/index";

const IncomingRequest = Request<unknown, IncomingRequestCfProperties>;

describe("Screen Recording Backend with R2 and KV", () => {
	it("responds with health check on GET /", async () => {
		const request = new IncomingRequest("http://example.com/");
		const ctx = createExecutionContext();
		const response = await worker.fetch(request, env, ctx);
		await waitOnExecutionContext(ctx);

		expect(response.status).toBe(200);
		const data = (await response.json()) as any;
		expect(data.status).toBe("ok");
		expect(data.r2Bucket).toBe("screen-recordings");
		expect(data.maxUploadBytes).toBe(95 * 1024 * 1024);
	});

	it("initializes upload with tokens, uploads video + thumbnail, streams with 304 caching, and supports markers & DELETE", async () => {
		const ctx = createExecutionContext();

		// 1. Initialize upload session with markers and expiry
		const initReq = new IncomingRequest("http://example.com/api/upload/init", {
			method: "POST",
			headers: { "Content-Type": "application/json" },
			body: JSON.stringify({
				title: "Bug Reproduction Video",
				expiresInDays: 7,
				markers: [{ timestampMs: 2500, label: "Crash tap" }],
				video: { contentType: "video/mp4", fileSize: 1024 },
				thumbnail: { contentType: "image/jpeg", fileSize: 512 },
			}),
		});

		const initResp = await worker.fetch(initReq, env, ctx);
		expect(initResp.status).toBe(201);
		const initData = (await initResp.json()) as any;
		expect(initData.uploadId).toBeDefined();
		expect(initData.uploadToken).toBeDefined();
		expect(initData.manageToken).toBeDefined();
		expect(initData.videoUploadUrl).toContain(`/api/upload/${initData.uploadId}/video`);

		const { uploadId, uploadToken, manageToken } = initData;

		// 2a. Reject PUT without valid upload token
		const fakeVideoBytes = new Uint8Array([0, 1, 2, 3, 4, 5, 6, 7, 8, 9]);
		const unauthPut = await worker.fetch(
			new IncomingRequest(`http://example.com/api/upload/${uploadId}/video`, {
				method: "PUT",
				headers: { "Content-Type": "video/mp4" },
				body: fakeVideoBytes,
			}),
			env,
			ctx
		);
		expect(unauthPut.status).toBe(401);

		// 2b. Reject disallowed XSS MIME type
		const xssPut = await worker.fetch(
			new IncomingRequest(`http://example.com/api/upload/${uploadId}/video`, {
				method: "PUT",
				headers: {
					"Content-Type": "text/html",
					"X-Upload-Token": uploadToken,
				},
				body: "<script>alert(1)</script>",
			}),
			env,
			ctx
		);
		expect(xssPut.status).toBe(415);

		// 2c. PUT video binary with valid token
		const videoResp = await worker.fetch(
			new IncomingRequest(`http://example.com/api/upload/${uploadId}/video`, {
				method: "PUT",
				headers: {
					"Content-Type": "video/mp4",
					"X-Upload-Token": uploadToken,
				},
				body: fakeVideoBytes,
			}),
			env,
			ctx
		);
		expect(videoResp.status).toBe(200);

		// 3. GET video stream + verify nosniff + 304 ETag caching
		const streamResp = await worker.fetch(
			new IncomingRequest(`http://example.com/stream/${uploadId}`),
			env,
			ctx
		);
		expect(streamResp.status).toBe(200);
		expect(streamResp.headers.get("Content-Type")).toBe("video/mp4");
		expect(streamResp.headers.get("X-Content-Type-Options")).toBe("nosniff");
		const etag = streamResp.headers.get("etag")!;
		expect(etag).toBeTruthy();

		const cachedResp = await worker.fetch(
			new IncomingRequest(`http://example.com/stream/${uploadId}`, {
				headers: { "If-None-Match": etag },
			}),
			env,
			ctx
		);
		expect(cachedResp.status).toBe(304);

		// 4. GET video player HTML with markers and playback speed buttons
		const playerResp = await worker.fetch(
			new IncomingRequest(`http://example.com/r/${uploadId}`),
			env,
			ctx
		);
		expect(playerResp.status).toBe(200);
		const html = await playerResp.text();
		expect(html).toContain("Bug Reproduction Video");
		expect(html).toContain("Crash tap");
		expect(html).toContain("1.2x");

		// 5. Public metadata must not leak secret tokens
		const metaResp = await worker.fetch(
			new IncomingRequest(`http://example.com/api/recordings/${uploadId}`),
			env,
			ctx
		);
		const metaJson = (await metaResp.json()) as any;
		expect(metaJson.uploadToken).toBeUndefined();
		expect(metaJson.manageToken).toBeUndefined();
		expect(metaJson.markers.length).toBe(1);

		// 6. DELETE with valid manageToken removes recording
		const delResp = await worker.fetch(
			new IncomingRequest(`http://example.com/api/recordings/${uploadId}`, {
				method: "DELETE",
				headers: { "X-Manage-Token": manageToken },
			}),
			env,
			ctx
		);
		expect(delResp.status).toBe(200);

		const afterDelete = await worker.fetch(
			new IncomingRequest(`http://example.com/stream/${uploadId}`),
			env,
			ctx
		);
		expect(afterDelete.status).toBe(404);

		await waitOnExecutionContext(ctx);
	});
});
