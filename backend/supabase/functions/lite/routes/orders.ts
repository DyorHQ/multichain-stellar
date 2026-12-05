// Limit orders: native offers on the Stellar DEX (DyorHQ on Stellar, plan step 3). Each change is a plan the phone
// signs step by step; the open orders and their fills are read from Horizon.
import { amountArg, bad, clientIp, json, readJson, Router, stringArg } from "../../_shared/http.ts";
import { cancelLimitOrder, editLimitOrder, listOrders, placeLimitOrder, priceArg } from "../../_shared/orders.ts";
import { user } from "./auth.ts";

export function register(router: Router): void {
  router.on("GET /v1/orders", async ({ req }) => json(await listOrders(await user(req))));

  router.on("POST /v1/orders/limit", async ({ req }) => {
    const u = await user(req);
    const body = await readJson<{ side?: unknown; sell?: unknown; buy?: unknown; amount?: unknown; price?: unknown }>(req);
    if (body.side !== "sell" && body.side !== "buy") throw bad("bad_arg", "side is sell or buy.");
    return json(await placeLimitOrder(u, {
      side: body.side,
      sell: stringArg(body.sell, "sell", 69),
      buy: stringArg(body.buy, "buy", 69),
      amount: amountArg(body.amount, "amount"),
      price: priceArg(body.price),
    }, clientIp(req)));
  });

  router.on("POST /v1/orders/cancel", async ({ req }) => {
    const u = await user(req);
    const body = await readJson<{ offerId?: unknown }>(req);
    return json(await cancelLimitOrder(u, stringArg(body.offerId, "offerId", 20), clientIp(req)));
  });

  router.on("POST /v1/orders/edit", async ({ req }) => {
    const u = await user(req);
    const body = await readJson<{ offerId?: unknown; amount?: unknown; price?: unknown }>(req);
    return json(await editLimitOrder(u, stringArg(body.offerId, "offerId", 20), amountArg(body.amount, "amount"), priceArg(body.price), clientIp(req)));
  });
}
