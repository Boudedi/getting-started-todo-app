###################################################
# Stage: base
#
# This base stage ensures all other stages are using the same base image
# and provides common configuration for all stages, such as the working dir.
###################################################
FROM node:22 AS base
WORKDIR /usr/local/app
ENV NPM_CONFIG_FETCH_RETRIES=5 \
    NPM_CONFIG_FETCH_RETRY_MINTIMEOUT=2000 \
    NPM_CONFIG_FETCH_RETRY_MAXTIMEOUT=20000 \
    NPM_CONFIG_FETCH_TIMEOUT=60000 \
    NPM_CONFIG_AUDIT=false \
    NPM_CONFIG_FUND=false
###################################################
# Stage: sqlite3-build
#
# Compiles the sqlite3 native binary in an isolated stage so that the
# backend stages can use ignore-scripts=true without breaking sqlite3.
# Only the compiled artifact is copied across — the scripts never land
# in any shipped image layer.
###################################################
FROM base AS sqlite3-build
COPY backend/package.json backend/package-lock.json ./
COPY .npmrc .
# Optional TLS CA (certs/harness-ca.crt): on Harness Cloud the egress proxy
# re-signs TLS traffic, so npm must trust its CA. The CA is only bind-mounted
# for the duration of the RUN: it is never copied into an image layer. When the
# file is absent (local builds), nothing changes.
# Diagnostic: if npm ci fails, print the tail of npm's debug log in the Harness logs.
RUN --mount=type=bind,source=certs,target=/certs \
    [ ! -f /certs/harness-ca.crt ] || export NODE_EXTRA_CA_CERTS=/certs/harness-ca.crt; \
    (npm ci || (echo '=== npm debug log ==='; tail -n 80 /root/.npm/_logs/*-debug-0.log; exit 1)) \
    && cd node_modules/sqlite3 && ../.bin/node-gyp rebuild --nodedir=/usr/local

################## CLIENT STAGES ##################

###################################################
# Stage: client-base
#
# This stage is used as the base for the client-dev and client-build stages,
# since there are common steps needed for each.
###################################################
FROM base AS client-base
# Wait for sqlite3-build to finish so the npm installs don't run in parallel
# (avoids stalls through the Harness Cloud egress proxy). Not part of the image.
COPY --from=sqlite3-build /usr/local/app/package.json /tmp/.wait-sqlite3
COPY client/package.json client/package-lock.json ./
COPY .npmrc .
RUN --mount=type=bind,source=certs,target=/certs \
    [ ! -f /certs/harness-ca.crt ] || export NODE_EXTRA_CA_CERTS=/certs/harness-ca.crt; \
    npm ci
COPY client/.eslintrc.cjs client/index.html client/vite.config.js ./
COPY client/public ./public
COPY client/src ./src

###################################################
# Stage: client-dev
#
# This stage is used for development of the client application. It sets
# the default command to start the Vite development server.
###################################################
FROM client-base AS client-dev
CMD ["npm", "run", "dev"]

###################################################
# Stage: client-build
#
# This stage builds the client application, producing static HTML, CSS, and
# JS files that can be served by the backend.
###################################################
FROM client-base AS client-build
RUN npm run build




###################################################
################  BACKEND STAGES  #################
###################################################

###################################################
# Stage: backend-base
#
# This stage is used as the base for the backend-dev and test stages, since
# there are common steps needed for each.
###################################################
FROM base AS backend-dev
# Wait for client-base to finish so the npm installs don't run in parallel.
# Not part of the image.
COPY --from=client-base /usr/local/app/package.json /tmp/.wait-client
COPY backend/package.json backend/package-lock.json ./
COPY .npmrc .
RUN --mount=type=bind,source=certs,target=/certs \
    [ ! -f /certs/harness-ca.crt ] || export NODE_EXTRA_CA_CERTS=/certs/harness-ca.crt; \
    npm ci
COPY --from=sqlite3-build /usr/local/app/node_modules/sqlite3/build \
    ./node_modules/sqlite3/build
COPY backend/spec ./spec
COPY backend/src ./src
CMD ["npm", "run", "dev"]

###################################################
# Stage: test
#
# This stage runs the tests on the backend. This is split into a separate
# stage to allow the final image to not have the test dependencies or test
# cases.
###################################################
FROM backend-dev AS test
RUN npm run test

###################################################
# Stage: final
#
# This stage is intended to be the final "production" image. It sets up the
# backend and copies the built client application from the client-build stage.
#
# It pulls the package.json and package-lock.json from the test stage to ensure that
# the tests run (without this, the test stage would simply be skipped).
###################################################
FROM base AS final
ENV NODE_ENV=production
COPY --from=test /usr/local/app/package.json /usr/local/app/package-lock.json ./
COPY .npmrc .
RUN --mount=type=bind,source=certs,target=/certs \
    [ ! -f /certs/harness-ca.crt ] || export NODE_EXTRA_CA_CERTS=/certs/harness-ca.crt; \
    npm ci --production && \
    npm cache clean --force
COPY --from=sqlite3-build /usr/local/app/node_modules/sqlite3/build \
    ./node_modules/sqlite3/build
COPY backend/src ./src
COPY --from=client-build /usr/local/app/dist ./src/static
EXPOSE 3000
CMD ["node", "src/index.js"]
