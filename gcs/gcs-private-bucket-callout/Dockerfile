# syntax=docker/dockerfile:1
FROM golang:1.22-alpine AS builder

WORKDIR /src

# Dependencies are pinned by go.sum, so the build is reproducible and does not
# resolve module versions at build time.
COPY go.mod go.sum ./
RUN go mod download

COPY main.go ./
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
    go build -mod=readonly -trimpath -ldflags="-s -w" -o /callout-server .

# Distroless static image, includes root CA certificates.
FROM gcr.io/distroless/static-debian12

COPY --from=builder /callout-server /callout-server

# Cloud Run injects PORT; 8080 is the default for local runs and must match
# `gcloud run deploy --port=8080`.
ENV PORT=8080
EXPOSE 8080

ENTRYPOINT ["/callout-server"]
