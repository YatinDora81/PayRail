FROM golang:1.27 AS build

WORKDIR /src

ARG SERVICE
ARG VERSION=dev

COPY go/go.mod go/go.mod ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download

COPY go/ ./

RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 GOOS=linux go build -trimpath \
      -ldflags="-s -w -X main.version=${VERSION}" \
      -o /out/app ./cmd/${SERVICE}

FROM gcr.io/distroless/static-debian13:nonroot AS runtime
ARG SERVICE
LABEL org.opencontainers.image.source="https://github.com/payrail/payrail" \
      org.opencontainers.image.title="payrail-${SERVICE}"
COPY --from=build /out/app /app
USER nonroot:nonroot
ENTRYPOINT ["/app"]