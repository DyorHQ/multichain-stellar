// Media (§6.9): upload tickets for a launch's picture (session), and the local stack's stand-in for Storage.
import { json, readJson, Router, stringArg } from "../../_shared/http.ts";
import { readLocal, receiveUpload } from "../../_shared/localmedia.ts";
import { signedUpload } from "../../_shared/media.ts";
import { user } from "./auth.ts";

/** The JSON object a request carries; other JSON reads as an object with no fields, which the route's own checks
 *  refuse with 400. */
async function body(req: Request): Promise<Record<string, unknown>> {
  const b = await readJson<unknown>(req);
  return (b !== null && typeof b === "object" && !Array.isArray(b) ? b : {}) as Record<string, unknown>;
}

export function register(router: Router): void {
  router.on("POST /v1/media/upload-url", async ({ req }) => {
    const u = await user(req);
    const b = await body(req);
    return json(await signedUpload(u, stringArg(b.contentType, "contentType", 40), Number(b.bytes)));
  });

  // Local stack only (testnet, LITE_LOCAL_STORAGE_DIR; 404 anywhere else): a signed upload, then the stored file.
  // Public, like the Storage bucket it stands in for; the upload's token is its own signature.
  router.on("PUT /v1/local-media/upload/:token", async ({ req, params }) => {
    await receiveUpload(params.token, req);
    return new Response(null, { status: 204 });
  });

  router.on("GET /v1/local-media/lite-media/*path", async ({ params }) => {
    const file = await readLocal(params.path);
    // Write-once: a path never changes. nosniff: a browser takes the file as its stored type only, never as HTML or
    // script it might read the bytes as.
    return new Response(file.bytes, {
      headers: { "content-type": file.contentType, "cache-control": "public, max-age=31536000, immutable", "x-content-type-options": "nosniff" },
    });
  });
}
