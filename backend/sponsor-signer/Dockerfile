# syntax=docker/dockerfile:1
# The sponsor signing service (README.md). Build from backend/:
#   docker build -f sponsor-signer/Dockerfile -t sponsor-signer .
# The image holds code only. The hot key (SIGNER_SECRET), the shared token (SIGNER_TOKEN) and the database URL
# (SIGNER_DB_URL) are the host's secrets, set there and never baked in. Dependencies come from the functions' own
# deno.json and deno.lock, resolved with --frozen, so the image runs exactly the Stellar SDK the API runs.
#
# Pin the base image by digest before a mainnet build (the tag below is for the reader):
#   docker buildx imagetools inspect denoland/deno:debian-2.9.7
# then build with --build-arg DENO_IMAGE=denoland/deno:debian-2.9.7@sha256:<digest>.
ARG DENO_IMAGE=denoland/deno:debian-2.9.7

FROM ${DENO_IMAGE}
WORKDIR /app
COPY supabase/functions/deno.json supabase/functions/deno.lock supabase/functions/package.json ./supabase/functions/
COPY supabase/functions/_shared/sponsor_protocol.ts supabase/functions/_shared/node_globals.ts ./supabase/functions/_shared/
COPY sponsor-signer/*.ts ./sponsor-signer/
RUN deno install --frozen --config supabase/functions/deno.json --entrypoint sponsor-signer/main.ts \
 && mkdir -p /data && chown deno:deno /data
USER deno
ENV SIGNER_STATE_PATH=/data/sponsor-signer-state.json PORT=8788
EXPOSE 8788
ENTRYPOINT ["deno", "run", "--frozen", "--cached-only", "--config", "supabase/functions/deno.json", \
  "--allow-net", "--allow-env", "--allow-read=/app,/data", "--allow-write=/data", "sponsor-signer/main.ts"]
