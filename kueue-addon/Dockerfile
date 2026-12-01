FROM --platform=${BUILDPLATFORM} golang:1.27.3 AS builder
ARG TARGETOS
ARG TARGETARCH
WORKDIR /go/src/open-cluster-management.io/addon-contrib/kueue-addon
COPY . .
RUN GOOS=${TARGETOS} \
    GOARCH=${TARGETARCH} \
    make build

FROM registry.access.redhat.com/ubi9/ubi-minimal:latest
ENV USER_UID=10001

COPY --from=builder /go/src/open-cluster-management.io/addon-contrib/kueue-addon/kueue-addon-controller /

USER ${USER_UID}
