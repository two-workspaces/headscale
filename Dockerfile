# Upstream's official Headscale image is distroless (no shell), so its pinned binary is
# copied onto Alpine, where a shell entrypoint can write the config, create the first user
# and print a join command. busybox-extras adds httpd for the notice page when the server
# can't start; jq reads the CLI's JSON.
FROM headscale/headscale:0.29.8 AS headscale

FROM alpine:3.24.4

RUN apk add --no-cache busybox-extras ca-certificates jq tzdata

COPY --from=headscale /ko-app/headscale /usr/local/bin/headscale
COPY --chmod=0755 railway-entrypoint.sh /usr/local/bin/railway-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/railway-entrypoint.sh"]
