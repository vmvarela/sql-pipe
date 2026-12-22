# The release executables are already statically linked. Copy a CA bundle
# so HTTP input works for HTTPS URLs without shipping a full operating system.
FROM --platform=$BUILDPLATFORM alpine:3.23 AS certificates
RUN apk add --no-cache ca-certificates && mkdir -p /runtime-tmp && chmod 1777 /runtime-tmp

FROM scratch
ARG TARGETARCH
# The build context is prepared by the release workflow, not downloaded here.
COPY --chmod=0755 binaries/${TARGETARCH}/sql-pipe /usr/local/bin/sql-pipe
COPY --from=certificates /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY LICENSE /LICENSE
COPY --from=certificates --chmod=1777 /runtime-tmp/ /tmp/
WORKDIR /tmp
USER 65532:65532
ENTRYPOINT ["/usr/local/bin/sql-pipe"]
