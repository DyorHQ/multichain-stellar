// How DyorHQ's sponsor signs what it pays for (DyorHQ on Stellar, plan step 2; DESIGN-stellar-native §2.4): an
// account's setup, a setup trustline (its sponsoring operation and the fee-bump that carries it) and a mainnet starter
// swap's fee-bump. plans.ts submitStep asks only once the sponsorship is reserved against the caps.
//
// - Testnet (env.sponsorSigning `local`): with SPONSOR_SECRET, here, exactly as before.
// - Mainnet (`remote`): through the sponsor signing service (backend/sponsor-signer), which holds the hot key outside
//   Supabase, checks each request against the three shapes DyorHQ pays for and its own daily limits, and answers the
//   signed envelope. No sponsor key is ever in these functions.
//
// Either way, what comes back is checked here before anything is sent: the same transaction the step's hash names
// (the fee-bump's inner one), the sponsor paying, no more than the most it may declare, and a valid signature of the
// sponsor's on it. A service that answers anything else is refused, and nothing is sent.
import { FeeBumpTransaction, Keypair, Transaction, TransactionBuilder } from "@stellar/stellar-sdk";
import { env, SponsorSigning } from "./env.ts";
import { ApiError, errorText } from "./http.ts";
import { requestSignature, SIGN_PATH, SignKind, SignRequest, SIGNATURE_HEADER, TIMESTAMP_HEADER } from "./sponsor_protocol.ts";
import { sponsorAddress, sponsorFeeBumpTx, sponsorKeypair } from "./stellar.ts";

/** How long the API waits for the signing service. */
export const SIGNER_TIMEOUT_MS = 10_000;

/** What the sponsor is asked to sign: the user-signed transaction of a step DyorHQ pays for. */
export interface Sponsoring {
  kind: SignKind;
  /** The transaction as the user signed it: the sponsor's own setup (activate), or the user's with its own fee 0. */
  tx: Transaction;
  /** setup_trustline and starter: the fee-bump's bid per operation, in stroops. */
  bid: bigint;
  /** The most the transaction that reaches the network may declare, in stroops. */
  maxFee: bigint;
  user: string;
  planId: string;
  stepId: string;
  /** The sponsorship reserved for it (lite.sponsorships). */
  sponsorship: string;
}

/** The refusal when the sponsor can't sign: nothing was sent, and to the user it is DyorHQ not paying right now (the
 *  same 429 sponsor_limit a sponsor short of XLM gives; a starter swap's reads as starter_unavailable). */
function cantSign(reason: string): ApiError {
  return new ApiError(429, "sponsor_limit", "DyorHQ can't pay network fees right now. Nothing was sent. Try again later.", { signer: reason });
}

/** Signs `s` as the sponsor and answers what to send: the setup with the sponsor's signature added, or the sponsor's
 *  fee-bump of the user's transaction. */
export async function sponsorSign(s: Sponsoring): Promise<Transaction | FeeBumpTransaction> {
  const signing = env.sponsorSigning;
  const out = signing.kind === "local" ? signLocally(s) : await signRemotely(s, signing);
  const problem = sponsoredProblem(s, out, sponsorAddress(), env.network.passphrase);
  if (problem) {
    console.error("sponsor: refused what the signer answered:", problem);
    throw cantSign("bad_answer");
  }
  return out;
}

/** With the sponsor's key here (testnet), as submitStep always did: the setup signed; otherwise the sponsor's half of a
 *  trustline's sponsorship signed (when it has an operation of the sponsor's) and its fee-bump built and signed. */
function signLocally(s: Sponsoring): Transaction | FeeBumpTransaction {
  const kp = sponsorKeypair();
  if (s.kind === "activate") {
    s.tx.sign(kp);
    return s.tx;
  }
  if (s.tx.operations.some((op) => op.source === kp.publicKey())) s.tx.sign(kp);
  const fb = sponsorFeeBumpTx(s.tx, s.bid, s.maxFee);
  fb.sign(kp);
  return fb;
}

/** Through the signing service: one signed request (sponsor_protocol.ts), one answer. Any failure to answer, or a
 *  refusal, is cantSign; the service's own reason is logged and carried in the refusal's detail, never the token. */
async function signRemotely(s: Sponsoring, signing: Extract<SponsorSigning, { kind: "remote" }>): Promise<Transaction | FeeBumpTransaction> {
  if (s.kind !== "activate") sponsorFeeBumpTx(s.tx, s.bid, s.maxFee); // fee_too_high before the service is asked
  const request: SignRequest = {
    network: env.network.name as "testnet" | "mainnet",
    kind: s.kind,
    envelope: s.tx.toEnvelope().toXDR("base64"),
    ...(s.kind === "activate" ? {} : { feeRate: s.bid.toString() }),
    maxFee: s.maxFee.toString(),
    user: s.user,
    planId: s.planId,
    stepId: s.stepId,
    sponsorship: s.sponsorship,
  };
  const body = JSON.stringify(request);
  const timestamp = Math.floor(Date.now() / 1000);
  let res: Response;
  try {
    res = await fetch(`${signing.url}${SIGN_PATH}`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        [TIMESTAMP_HEADER]: String(timestamp),
        [SIGNATURE_HEADER]: await requestSignature(signing.token, timestamp, body),
      },
      body,
      signal: AbortSignal.timeout(SIGNER_TIMEOUT_MS),
      redirect: "error",
    });
  } catch (err) {
    console.error("sponsor: the signing service didn't answer:", errorText(err, 200));
    throw cantSign("unreachable");
  }
  const answer = await res.json().catch(() => null) as { envelope?: unknown; error?: unknown } | null;
  if (!res.ok || !answer || typeof answer.envelope !== "string") {
    const reason = answer && typeof answer.error === "string" && /^[a-z_]{1,40}$/.test(answer.error) ? answer.error : `http_${res.status}`;
    console.warn("sponsor: the signing service refused:", reason);
    throw cantSign(reason);
  }
  try {
    return TransactionBuilder.fromXDR(answer.envelope, env.network.passphrase) as Transaction | FeeBumpTransaction;
  } catch {
    throw cantSign("bad_answer");
  }
}

/** Why `out` isn't what the sponsor should send for `s`, or null when it is: for a setup, the very transaction the
 *  user signed, carrying the sponsor's valid signature; for a trustline or a starter swap, a fee-bump paid by the
 *  sponsor whose inner transaction is the very one the user signed, declaring at most `s.maxFee`, carrying the sponsor's
 *  valid signature (and, for a trustline with an operation of the sponsor's, the inner one signed by the sponsor too). */
export function sponsoredProblem(s: Sponsoring, out: Transaction | FeeBumpTransaction, sponsor: string, passphrase: string): string | null {
  const signer = Keypair.fromPublicKey(sponsor);
  const hint = Buffer.from(signer.signatureHint());
  const signedBySponsor = (tx: Transaction | FeeBumpTransaction) => {
    const hash = tx.hash();
    return tx.signatures.some((sig) => Buffer.from(sig.hint()).equals(hint) && signer.verify(hash, sig.signature()));
  };
  const want = s.tx.hash().toString("hex");
  if (s.kind === "activate") {
    if (out instanceof FeeBumpTransaction) return "a setup came back as a fee-bump";
    if (out.networkPassphrase !== passphrase) return "another network's transaction";
    if (out.hash().toString("hex") !== want) return "not the setup the user signed";
    if (out.source !== sponsor) return "the setup's source isn't the sponsor";
    if (BigInt(out.fee) > s.maxFee) return "the setup declares more than its cap";
    if (!signedBySponsor(out)) return "no valid signature of the sponsor's";
    return null;
  }
  if (!(out instanceof FeeBumpTransaction)) return "no fee-bump came back";
  if (out.networkPassphrase !== passphrase) return "another network's transaction";
  if (out.innerTransaction.hash().toString("hex") !== want) return "the fee-bump carries another transaction";
  if (out.feeSource !== sponsor) return "the fee-bump isn't paid by the sponsor";
  if (BigInt(out.fee) > s.maxFee) return "the fee-bump declares more than its cap";
  if (!signedBySponsor(out)) return "no valid signature of the sponsor's on the fee-bump";
  if (s.kind === "setup_trustline" && s.tx.operations.some((op) => op.source === sponsor) && !signedBySponsor(out.innerTransaction)) {
    return "the trustline's sponsoring operation isn't signed by the sponsor";
  }
  return null;
}
