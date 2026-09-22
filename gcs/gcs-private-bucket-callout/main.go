// Command callout-server is an Envoy ext_proc callout that injects a Google
// Cloud OAuth2 access token as an "authorization" request header, so that an
// internal Application Load Balancer can read objects from a private Cloud
// Storage bucket via a backend bucket.
//
// It is designed for small Cloud Run instances that scale horizontally. The
// initial token is fetched before binding the listening port, so the first
// request that arrives gets a fast response. Cloud Run queues requests while
// the startup occurs. A background ticker then keeps the cached token fresh,
// avoiding any refresh delay from impacting a client request. Cloud Run's
// default request-based CPU is sufficient for the ticker; CPU always allocated
// (--no-cpu-throttling) is optional.
//
// Author: Chris Madden
package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"os"
	"os/signal"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"cloud.google.com/go/compute/metadata"
	corev3 "github.com/envoyproxy/go-control-plane/envoy/config/core/v3"
	extprocv3 "github.com/envoyproxy/go-control-plane/envoy/service/ext_proc/v3"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/health"
	"google.golang.org/grpc/health/grpc_health_v1"
	"google.golang.org/grpc/status"
)

const (
	defaultPort = "8080"

	// tokenPath requests an OAuth2 access token downscoped strictly to
	// read-only Cloud Storage access (devstorage.read_only) rather than the
	// default broad cloud-platform scope. Even if the service account were
	// accidentally granted write or non-GCS IAM permissions later, tokens
	// received from this callout cannot be used for writes or other GCP APIs.
	tokenPath = "instance/service-accounts/default/token?enforce_scopes=true&scopes=https://www.googleapis.com/auth/devstorage.read_only"

	// metadataTimeout bounds a single metadata server lookup.
	metadataTimeout = 5 * time.Second

	// defaultRefreshMargin is how long before expiry the token is refreshed.
	//
	// The Cloud Run metadata server mints tokens valid for 30 minutes (1800s).
	// Until less than 4 minutes (240s) are remaining, the metadata server
	// returns the same cached token.
	//
	// To fit this behavior we refresh with 3 minutes (180s) remaining,
	// enough time to ensure a new token is minted and also give a little slack
	// for retries or delayed scheduling due to Cloud Run CPU throttling.
	//
	// This is observed, and not documented behavior. Override with the
	// TOKEN_REFRESH_MARGIN_SECONDS environment variable if it changes.
	defaultRefreshMargin = 3 * time.Minute

	// minRefreshInterval floors the refresh period so an unexpectedly
	// short-lived token cannot produce a hot loop against the metadata server.
	minRefreshInterval = 30 * time.Second

	// retryInterval is the backoff after a failed refresh once serving.
	retryInterval = 10 * time.Second

	// initialRetryInterval is the fast retry interval used during container
	// startup before the listening port is bound.
	initialRetryInterval = 100 * time.Millisecond

	// maxConcurrentStreams advertises stream headroom higher than expected
	// to avoid refusing requests that arrive at the instance.
	maxConcurrentStreams = 500

	// http2WindowSize sets a 1 MiB initial flow-control window per stream and
	// connection to prevent HTTP/2 WINDOW_UPDATE stalls at high QPS.
	http2WindowSize = 1 << 20
)

// refreshMargin is how long before expiry the token is refreshed. It is
// resolved once at startup by resolveRefreshMargin.
var refreshMargin = defaultRefreshMargin

// Pre-allocated singleton responses for non-header phases so widening
// supportedEvents in LbTrafficExtension never causes per-request allocations.
var (
	emptyResponseHeaders = &extprocv3.ProcessingResponse{
		Response: &extprocv3.ProcessingResponse_ResponseHeaders{ResponseHeaders: &extprocv3.HeadersResponse{}},
	}
	emptyRequestBody = &extprocv3.ProcessingResponse{
		Response: &extprocv3.ProcessingResponse_RequestBody{RequestBody: &extprocv3.BodyResponse{}},
	}
	emptyResponseBody = &extprocv3.ProcessingResponse{
		Response: &extprocv3.ProcessingResponse_ResponseBody{ResponseBody: &extprocv3.BodyResponse{}},
	}
	emptyRequestTrailers = &extprocv3.ProcessingResponse{
		Response: &extprocv3.ProcessingResponse_RequestTrailers{RequestTrailers: &extprocv3.TrailersResponse{}},
	}
	emptyResponseTrailers = &extprocv3.ProcessingResponse{
		Response: &extprocv3.ProcessingResponse_ResponseTrailers{ResponseTrailers: &extprocv3.TrailersResponse{}},
	}
)

// tokenResponse is the metadata server's access token document.
type tokenResponse struct {
	AccessToken string `json:"access_token"`
	ExpiresIn   int    `json:"expires_in"`
}

type server struct {
	extprocv3.UnimplementedExternalProcessorServer

	// cachedResp holds the pre-built ProcessingResponse containing
	// "authorization: Bearer <token>". Pre-building the entire protobuf
	// response tree on refresh eliminates all response heap allocations
	// on the hot request path which reduces Go garbage collection tasks.
	cachedResp atomic.Pointer[extprocv3.ProcessingResponse]

	// ready is closed once the first access token has been cached in RAM.
	ready     chan struct{}
	readyOnce sync.Once

	instanceID string
}

func newServer(instanceID string) *server {
	return &server{
		ready:      make(chan struct{}),
		instanceID: instanceID,
	}
}

// headerResponse returns the pre-built ProcessingResponse. If called before the
// initial token fetch has completed, it waits for s.ready or for ctx to be
// cancelled, ensuring a cold-start request never receives UNAVAILABLE while the
// first token is in flight.
func (s *server) headerResponse(ctx context.Context) (*extprocv3.ProcessingResponse, bool) {
	if p := s.cachedResp.Load(); p != nil {
		return p, true
	}
	select {
	case <-s.ready:
		if p := s.cachedResp.Load(); p != nil {
			return p, true
		}
	case <-ctx.Done():
	}
	return nil, false
}

// waitForInitialToken fetches the initial token before the server binds its
// listening port ensuring a valid token is cached in RAM before requests are
// sent by Cloud Run to the newly started instance.
func (s *server) waitForInitialToken(ctx context.Context) time.Duration {
	for {
		next := s.refreshOnce()
		if p := s.cachedResp.Load(); p != nil {
			return next
		}
		select {
		case <-ctx.Done():
			return retryInterval
		case <-time.After(initialRetryInterval):
		}
	}
}

// runRefreshLoop keeps the cached token fresh until ctx is cancelled.
//
// Cloud Run's default request-based CPU throttles the container to a near-zero
// baseline between requests, but the lightweight timer-based refresh is
// observed to still refresh on schedule on an idle instance. If a refresh were
// ever missed, the next client request pays a single uncached metadata lookup
// (~20-40ms) on the hot path.
func (s *server) runRefreshLoop(ctx context.Context, interval time.Duration) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if next := s.refreshOnce(); next != interval {
				interval = next
				ticker.Reset(next)
			}
		}
	}
}

// refreshOnce fetches a token, pre-builds the immutable ProcessingResponse, and
// stores it atomically, returning how long to wait before the next attempt.
func (s *server) refreshOnce() time.Duration {
	ctx, cancel := context.WithTimeout(context.Background(), metadataTimeout)
	defer cancel()

	raw, err := metadata.GetWithContext(ctx, tokenPath)
	if err != nil {
		log.Printf("[ERROR] [%s] Metadata token fetch failed, retrying in %s: %v", s.instanceID, retryInterval, err)
		return retryInterval
	}

	var tok tokenResponse
	if err := json.Unmarshal([]byte(raw), &tok); err != nil {
		log.Printf("[ERROR] [%s] Metadata token parse failed, retrying in %s: %v", s.instanceID, retryInterval, err)
		return retryInterval
	}
	if tok.AccessToken == "" || tok.ExpiresIn <= 0 {
		log.Printf("[ERROR] [%s] Metadata returned an empty or expired token, retrying in %s", s.instanceID, retryInterval)
		return retryInterval
	}

	// Pre-build the complete protobuf response tree once per refresh
	// so Process() allocates zero response structs on the per-request hot path.
	resp := &extprocv3.ProcessingResponse{
		Response: &extprocv3.ProcessingResponse_RequestHeaders{
			RequestHeaders: &extprocv3.HeadersResponse{
				Response: &extprocv3.CommonResponse{
					HeaderMutation: &extprocv3.HeaderMutation{
						SetHeaders: []*corev3.HeaderValueOption{{
							// HTTP/2 header names must be lowercase.
							Header: &corev3.HeaderValue{
								Key:      "authorization",
								RawValue: []byte("Bearer " + tok.AccessToken),
							},
							AppendAction: corev3.HeaderValueOption_OVERWRITE_IF_EXISTS_OR_ADD,
						}},
					},
				},
			},
		},
	}
	s.cachedResp.Store(resp)
	s.readyOnce.Do(func() { close(s.ready) })

	next := time.Duration(tok.ExpiresIn)*time.Second - refreshMargin
	if next < minRefreshInterval {
		next = minRefreshInterval
	}

	log.Printf("[INFO] [%s] Refreshed access token (expires in %ds, next refresh in %s).", s.instanceID, tok.ExpiresIn, next)
	return next
}

func (s *server) Process(stream extprocv3.ExternalProcessor_ProcessServer) error {
	for {
		req, err := stream.Recv()
		if errors.Is(err, io.EOF) || status.Code(err) == codes.Canceled {
			return nil
		}
		if err != nil {
			log.Printf("[ERROR] [%s] Stream receive failed: %v", s.instanceID, err)
			return err
		}

		resp, err := s.respond(stream.Context(), req)
		if err != nil {
			return err
		}
		if resp == nil {
			continue
		}
		if err := stream.Send(resp); err != nil {
			log.Printf("[ERROR] [%s] Stream send failed: %v", s.instanceID, err)
			return err
		}
	}
}

// respond returns the reply for a single processing request using zero heap
// allocations on the hot path.
func (s *server) respond(ctx context.Context, req *extprocv3.ProcessingRequest) (*extprocv3.ProcessingResponse, error) {
	switch req.Request.(type) {
	case *extprocv3.ProcessingRequest_RequestHeaders:
		resp, ok := s.headerResponse(ctx)
		if !ok {
			log.Printf("[ERROR] [%s] No access token cached; rejecting callout.", s.instanceID)
			return nil, status.Error(codes.Unavailable, "no access token available")
		}
		return resp, nil

	case *extprocv3.ProcessingRequest_ResponseHeaders:
		return emptyResponseHeaders, nil
	case *extprocv3.ProcessingRequest_RequestBody:
		return emptyRequestBody, nil
	case *extprocv3.ProcessingRequest_ResponseBody:
		return emptyResponseBody, nil
	case *extprocv3.ProcessingRequest_RequestTrailers:
		return emptyRequestTrailers, nil
	case *extprocv3.ProcessingRequest_ResponseTrailers:
		return emptyResponseTrailers, nil
	default:
		log.Printf("[WARN] [%s] Ignoring unrecognized processing request %T.", s.instanceID, req.Request)
		return nil, nil
	}
}

// resolveRefreshMargin reads TOKEN_REFRESH_MARGIN_SECONDS once at startup,
// falling back to defaultRefreshMargin when it is unset or invalid.
func resolveRefreshMargin() time.Duration {
	if v := os.Getenv("TOKEN_REFRESH_MARGIN_SECONDS"); v != "" {
		if n, err := strconv.Atoi(v); err == nil && n > 0 {
			return time.Duration(n) * time.Second
		}
		log.Printf("[WARN] Ignoring invalid TOKEN_REFRESH_MARGIN_SECONDS=%q.", v)
	}
	return defaultRefreshMargin
}

// instanceSuffix returns the last six characters of the Cloud Run instance ID
// to ease viewing of single line log message summaries.
func instanceSuffix() string {
	id, err := metadata.InstanceIDWithContext(context.Background())
	if err != nil || len(id) < 6 {
		return "local0"
	}
	return id[len(id)-6:]
}

func main() {
	port := os.Getenv("PORT")
	if port == "" {
		port = defaultPort
	}

	refreshMargin = resolveRefreshMargin()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	s := newServer(instanceSuffix())

	// Fetch the initial token BEFORE calling net.Listen so that requests
	// are held by Cloud Run and only received by the instance after a valid
	// token is cached in RAM.
	initialInterval := s.waitForInitialToken(ctx)
	if ctx.Err() != nil {
		log.Printf("[INFO] [%s] Shutdown signal received during startup; exiting before serving.", s.instanceID)
		return
	}

	lis, err := net.Listen("tcp", ":"+port)
	if err != nil {
		log.Fatalf("[FATAL] [%s] Failed to listen on :%s: %v", s.instanceID, port, err)
	}

	go s.runRefreshLoop(ctx, initialInterval)

	grpcServer := grpc.NewServer(
		grpc.MaxConcurrentStreams(maxConcurrentStreams),
		grpc.InitialWindowSize(http2WindowSize),
		grpc.InitialConnWindowSize(http2WindowSize),
	)
	extprocv3.RegisterExternalProcessorServer(grpcServer, s)
	grpc_health_v1.RegisterHealthServer(grpcServer, health.NewServer())

	go func() {
		<-ctx.Done()
		log.Printf("[INFO] [%s] Shutdown signal received; draining.", s.instanceID)
		grpcServer.GracefulStop()
	}()

	log.Printf("[INFO] [%s] Starting ext_proc callout server on :%s.", s.instanceID, port)
	if err := grpcServer.Serve(lis); err != nil {
		log.Fatalf("[FATAL] [%s] Server exited: %v", s.instanceID, err)
	}
}
