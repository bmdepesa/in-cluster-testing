# In-cluster test runner for the backend e2e tests that need only a Rancher URL and a cluster name.
#
# Build (from the workspace folder, so that nothing under tests/ is modified):
#   docker buildx build -f in-cluster-testing/image/Dockerfile \
#     --build-context runner=in-cluster-testing/image -t <registry>/rancher-in-cluster-tests:<tag> tests/
#
# The test sources are compiled when the Job starts, because the //go:build version tags (!2.12 and so on)
# depend on the Rancher version of the target server. The module and build caches are warmed here,
# so the runtime compile needs no network access.
FROM registry.suse.com/bci/golang:1.27

ARG KUBECTL_VERSION=v1.33.0
ARG GOTESTSUM_VERSION=v1.13.0

RUN zypper -n install jq curl gzip tar && zypper clean -a

RUN curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/$(go env GOARCH)/kubectl" && \
    chmod 0755 /usr/local/bin/kubectl

ENV GOPATH=/opt/go GOCACHE=/opt/gocache GOFLAGS=-mod=readonly CGO_ENABLED=0
ENV PATH=${PATH}:/opt/go/bin

WORKDIR /src/tests
COPY go.mod go.sum ./
RUN go install gotest.tools/gotestsum@${GOTESTSUM_VERSION} && go mod download
COPY . .

COPY --from=runner manifest.tsv entrypoint.sh /opt/runner/
RUN chmod 0755 /opt/runner/entrypoint.sh

# Warm the build cache: compile (but run nothing) every selected package.
RUN grep -v '^#' /opt/runner/manifest.tsv | cut -f1 | sort -u | \
    while read -r pkg; do go test -tags=validation -vet=off -run '^$' "./${pkg}" || exit 1; done

# Run as an unprivileged user. The caches must stay writable for the runtime compile.
RUN useradd -u 10001 -m tester && chown -R tester /opt/gocache /src && mkdir -p /results && chown tester /results
USER 10001
ENV HOME=/home/tester GOPROXY=off RESULTS_DIR=/results

ENTRYPOINT ["/opt/runner/entrypoint.sh"]
