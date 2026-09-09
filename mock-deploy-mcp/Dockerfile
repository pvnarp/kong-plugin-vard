# mock-deploy-mcp: the offline MCP upstream for the Vard demo.

# The build context is this directory, matching `build: ./mock-deploy-mcp` in
# docker-compose.yml, so it cannot reach ../fixtures. That is why the ticket payload
# also ships as the generated src/ticket-fixture.ts. The .md file stays the source of
# truth: mount ./fixtures at /app/fixtures and it wins at runtime, which is the fast
# loop for editing the injection payload with no rebuild.

# Both stages pin an exact Node patch rather than the floating `22-alpine` tag, so a
# rebuild six months from now produces the same image. Bump it deliberately.
# To pin harder, replace the tag with a digest:
#   FROM node:22.23.2-alpine@sha256:<digest>
# Read the digest with: docker buildx imagetools inspect node:22.23.2-alpine

# Dependencies come from package-lock.json through `npm ci`, never `npm install`:
# `ci` fails when the lockfile and package.json disagree instead of quietly resolving
# a newer tree, and it never writes the lockfile.
FROM node:22.23.2-alpine AS build
WORKDIR /app
COPY package.json package-lock.json tsconfig.json ./
RUN npm ci --ignore-scripts --no-audit --no-fund
COPY scripts ./scripts
COPY src ./src
RUN npm run build

FROM node:22.23.2-alpine
ENV NODE_ENV=production PORT=8080 MCP_PATH=/mcp VARD_FIXTURES=/app/fixtures
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund && npm cache clean --force
COPY --from=build /app/dist ./dist
EXPOSE 8080
HEALTHCHECK --interval=10s --timeout=3s --retries=5 \
  CMD wget -qO- http://127.0.0.1:8080/health || exit 1
USER node
CMD ["node", "dist/server.js"]
