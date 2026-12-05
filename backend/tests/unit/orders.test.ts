// Limit orders (DyorHQ on Stellar, plan step 3): the price a user types becomes the exact fraction the network stores
// (two int32s), the review shows that fraction back, and a sell order's proceeds round down. The verifier's rule for
// the offer itself is judged by the shared vectors (Vectors/verifier.json, "limit …" and "cancel …").
import { assertEquals, assertThrows } from "jsr:@std/assert@1";
import { setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const { priceFraction, priceShown, proceeds, priceArg, PRICE_PART_MAX, listedSpecs } = await import("../../supabase/functions/_shared/orders.ts");
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");

Deno.test("a price that fits two int32s is stored exactly, in lowest terms", () => {
  assertEquals(priceFraction("0.2"), { n: 1, d: 5 });
  assertEquals(priceFraction("1"), { n: 1, d: 1 });
  assertEquals(priceFraction("12.5"), { n: 25, d: 2 });
  assertEquals(priceFraction("0.1234567"), { n: 1234567, d: 10_000_000 });
  assertEquals(priceFraction("2147483647"), { n: 2147483647, d: 1 });
});

Deno.test("a price that doesn't fit becomes the closest fraction that does", () => {
  // The best rational approximations with both parts within an int32 (Python's Fraction.limit_denominator agrees).
  assertEquals(priceFraction("0.12345678901234"), { n: 245540581, d: 1988878724 });
  assertEquals(priceFraction("3.14159265358979"), { n: 1434877259, d: 456735617 });
  assertEquals(priceFraction("1234567.89012345678"), null, "past 14 decimal places is refused, not read");
  assertEquals(priceFraction("1234567.89012345"), priceFraction("1234567.89012345"));
  assertEquals(priceFraction("0.00000000123457"), { n: 1, d: 809998623 });
  assertEquals(priceFraction("0.33333333333333"), { n: 1, d: 3 });
  for (const p of ["0.12345678901234", "3.14159265358979", "1234567.89012345", "0.00000000123457"]) {
    const f = priceFraction(p)!;
    assertEquals(BigInt(f.n) <= PRICE_PART_MAX && BigInt(f.d) <= PRICE_PART_MAX && f.n > 0 && f.d > 0, true, p);
  }
});

Deno.test("a price the network can't store, or that isn't a plain positive decimal, is refused", () => {
  for (const p of ["0", "0.0", "-1", "1e3", "abc", "", ".5", "5.", "1,5", "2147483648", "0.0000000001", "1.000000000000001"]) {
    assertEquals(priceFraction(p), null, p);
  }
  assertThrows(() => priceArg("0"), ApiError);
  assertThrows(() => priceArg(0.5), ApiError);
  assertEquals(priceArg(" 0.25 "), { n: 1, d: 4 });
});

Deno.test("the review shows the stored fraction, and a sell order's proceeds round down", () => {
  assertEquals(priceShown({ n: 1, d: 5 }), "0.2");
  assertEquals(priceShown({ n: 1, d: 3 }), "0.33333333333333");
  assertEquals(priceShown({ n: 25, d: 2 }), "12.5");
  assertEquals(priceShown({ n: 7, d: 1 }), "7");
  assertEquals(proceeds(100_000_000n, { n: 1, d: 5 }), 20_000_000n);
  assertEquals(proceeds(10n, { n: 1, d: 3 }), 3n);
});

Deno.test("only listed classic assets may be traded, by spec", () => {
  const specs = listedSpecs();
  assertEquals(specs.includes("native"), true);
  assertEquals(specs.every((s) => s === "native" || /^[A-Za-z0-9]{1,12}:G[A-Z2-7]{55}$/.test(s)), true);
});
