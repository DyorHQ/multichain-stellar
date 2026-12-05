// The service's HTTP side: POST /v1/sign, and GET /v1/health for the host's checks. A sign request is answered only
// after, in order: its token signature and moment (sponsor_protocol.ts), its shape (templates.ts readRequest,
// checkRequest), the API's records of it (records.ts), and today's count (ledger.ts), which is written before the
// signature leaves. Every refusal answers a short code and logs why; nothing logged or answered holds a secret.
import {
  HEALTH_PATH,
  MAX_BODY_BYTES,
  requestIsSigned,
  SIGN_PATH,
  SIGNATURE_HEADER,
  SignResponse,
  TIMESTAMP_HEADER,
} from "../supabase/functions/_shared/sponsor_protocol.ts";
import type { SignerConfig } from "./config.ts";
import type { Ledger } from "./ledger.ts";
import { checkRecords, type Records } from "./records.ts";
import { checkRequest, readRequest, Refusal, sign } from "./templates.ts";

export interface ServiceDeps {
  cfg: SignerConfig;
  ledger: Ledger;
  /** Null: no records to check (a testnet service without SIGNER_DB_URL). */
  records: Records | null;
  now?: () => number;
  log?: (line: string) => void;
}

const answer = (status: number, body: unknown) => Response.json(body, { status, headers: { "cache-control": "no-store" } });

export function createHandler(deps: ServiceDeps): (req: Request) => Promise<Response> {
  const now = deps.now ?? Date.now;
  const log = deps.log ?? ((line: string) => console.log(line));
  return async (req) => {
    const url = new URL(req.url);
    if (url.pathname === HEALTH_PATH && req.method === "GET") {
      return answer(200, { ok: true, network: deps.cfg.network, sponsor: deps.cfg.key.publicKey() });
    }
    if (url.pathname !== SIGN_PATH) return answer(404, { error: "not_found", message: "Not found." });
    if (req.method !== "POST") return answer(405, { error: "method_not_allowed", message: "POST only." });
    const length = Number(req.headers.get("content-length") ?? "0");
    if (length > MAX_BODY_BYTES) return answer(413, { error: "too_large", message: "The request is too large." });
    const body = await req.text();
    if (body.length > MAX_BODY_BYTES) return answer(413, { error: "too_large", message: "The request is too large." });
    const nowMs = now();
    if (!(await requestIsSigned(deps.cfg.token, req.headers.get(TIMESTAMP_HEADER), req.headers.get(SIGNATURE_HEADER), body, Math.floor(nowMs / 1000)))) {
      log("sign: refused unauthenticated");
      return answer(401, { error: "unauthenticated", message: "The request isn't signed, or is too old." });
    }
    try {
      const request = readRequest(body);
      const checked = checkRequest(request, deps.cfg, Math.floor(nowMs / 1000));
      if (deps.records) {
        await checkRecords(deps.records, {
          kind: checked.kind,
          user: checked.user,
          planId: request.planId,
          stepId: request.stepId,
          stepHash: checked.stepHash,
          sponsorship: request.sponsorship,
          fee: checked.fee,
        });
      }
      await deps.ledger.commit({ kind: checked.kind, stepHash: checked.stepHash, fee: checked.fee, reserves: checked.reserves }, nowMs);
      const envelope = sign(checked, deps.cfg);
      log(`sign: ${checked.kind} for ${checked.user} step ${checked.stepHash} fee ${checked.fee} reserves ${checked.reserves}`);
      return answer(200, { envelope } satisfies SignResponse);
    } catch (err) {
      if (err instanceof Refusal) {
        log(`sign: refused ${err.code}: ${err.message}`);
        return answer(err.status, { error: err.code, message: "Refused." });
      }
      log(`sign: failed: ${err instanceof Error ? err.message.slice(0, 200) : "error"}`);
      return answer(500, { error: "internal", message: "Something went wrong." });
    }
  };
}
