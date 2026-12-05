package APIProxy;
use Dancer2;
use LWP::UserAgent;
use HTTP::Message ();
use URI;
use URI::Escape qw(uri_escape_utf8);
use Dancer2::Plugin::Cache::CHI;
use File::Basename qw(dirname);
use File::Spec;
use Time::HiRes qw(time);
use Try::Tiny;
use APIProxy::Config;
use APIProxy::RateLimiter;
use APIProxy::CachePolicy;
use Socket qw(AF_INET AF_INET6 inet_pton);

our $VERSION = '3.0.0';

# Configuration
my $MAX_REDIRECTS = 5;

# Load and validate the complete policy before registering any API routes.
my $api_config_file = $ENV{APIPROXY_APIS_FILE}
  || File::Spec->catfile(dirname(__FILE__), '..', 'apis.yml');
my $apis = APIProxy::Config->load_file($api_config_file);
my $rate_limiter = APIProxy::RateLimiter->new;
my $trusted_proxy_hops = $ENV{APIPROXY_TRUSTED_PROXY_HOPS} // 0;
die "APIPROXY_TRUSTED_PROXY_HOPS must be an integer from 0 to 10\n"
    unless $trusted_proxy_hops =~ /\A\d+\z/ && $trusted_proxy_hops <= 10;

# Use the socket peer by default, regardless of Dancer's behind_proxy setting.
# Only opt into forwarded addresses after verifying the ingress's hop count.
sub client_ip {
    my $peer = request->env->{REMOTE_ADDR} // 'unknown';
    return $peer unless $trusted_proxy_hops;
    my @chain = split /\s*,\s*/, request->header('X-Forwarded-For') // '';
    push @chain, $peer;
    return $peer if @chain <= $trusted_proxy_hops;
    my $candidate = $chain[-1 - $trusted_proxy_hops];
    return $peer unless eval { inet_pton(AF_INET, $candidate) || inet_pton(AF_INET6, $candidate) };
    return $candidate;
}

sub check_rate_limit {
    my ($api_name, $scope, $identity, $policy) = @_;
    return unless $policy;
    my $result = eval { $rate_limiter->check($scope, $identity, $policy) };
    unless ($result) {
        warn "Rate limit backend unavailable for $api_name\n";
        return error_response(503, 'Request limiter unavailable; please try again shortly');
    }
    unless ($result->{allowed}) {
        response_header 'Retry-After' => $result->{retry_after};
        return error_response(429, 'Too many requests; please try again later');
    }
    return;
}

sub apply_cors {
    my ($api) = @_;
    my $origins = $api->{cors}{allowed_origins};
    my $origin = request->header('Origin');
    response_header 'Access-Control-Expose-Headers' => 'Retry-After';
    if (grep { $_ eq '*' } @$origins) {
        response_header 'Access-Control-Allow-Origin' => '*';
        return 1;
    }
    response_header 'Vary' => 'Origin';
    return 1 unless defined $origin;
    return 0 unless grep { $_ eq $origin } @$origins;
    response_header 'Access-Control-Allow-Origin' => $origin;
    return 1;
}

# Logging helper
sub log_request {
  my ($api_name, $params, $status, $duration) = @_;
  my $timestamp = time();
  my $log_entry = {
    timestamp => $timestamp,
    api       => $api_name,
    params    => $params,
    status    => $status,
    duration  => $duration,
    ip        => client_ip(),
  };

  warn to_json($log_entry) . "\n";
}

get '/' => sub {
  template 'index' => {
    title          => 'API Proxy',
    version        => $VERSION,
    supported_apis => [ sort keys %$apis ],
  };
};

my $api_route = sub {
  my $api_name = route_parameters->get('api');
  my $api = $apis->{$api_name};

  return error_response(404, "API '$api_name' not found") unless $api;

  # Start timing the request
  my $start_time = time();

  return error_response(403, 'Origin is not allowed') unless apply_cors($api);
  return error_response(414, 'Query string is too long')
    if length(request->env->{QUERY_STRING} // '') > 8192;
  my $input = {};
  my $query = query_parameters;
  $input->{$_} = [ $query->get_all($_) ] for $query->keys;
  my ($params, $validation_error) = APIProxy::Config->validate_params($api, $input);
  return error_response(400, $validation_error) if $validation_error;

  # Check API key
  my $api_key = $ENV{$api->{key}};
  return error_response(500, 'Server API key is not configured') unless $api_key;

  my $limited = check_rate_limit($api_name, 'per_ip', $api_name . ':' . client_ip(), $api->{rate_limits}{per_ip});
  return $limited if defined $limited;

  my $cache_key;

  # Check cache if enabled
  if ($api->{cache}{enabled}) {
    $cache_key = join(':', uri_escape_utf8($api_name), map {
      uri_escape_utf8($_) . '=' . uri_escape_utf8($params->{$_})
    } sort keys %$params);
    my $cached_response = cache->get($cache_key);
    if (defined $cached_response) {
      my $duration = time() - $start_time;
      log_request($api_name, $params, 'cached', $duration);
      return upstream_response(
        $cached_response->{status},
        $cached_response->{content},
        $cached_response->{headers},
      );
    }
  }

  # Cache hits count toward the per-IP limit but not this shared key budget.
  $limited = check_rate_limit($api_name, 'upstream', $api->{key}, $api->{rate_limits}{upstream});
  return $limited if defined $limited;

  # Construct URL and encode each query component independently so values
  # cannot add parameters and Unicode is sent as UTF-8.
  my $url = $api->{url};
  $url =~ s/KEY_HERE/uri_escape_utf8($api_key)/ge;
  my $uri = URI->new($url);
  my $upstream_query = $uri->query // '';
  my @query_params = map {
    uri_escape_utf8($_) . '=' . uri_escape_utf8($params->{$_})
  } sort keys %$params;
  if (@query_params) {
    $upstream_query .= '&' if length $upstream_query;
    $upstream_query .= join '&', @query_params;
  }
  $uri->query($upstream_query);
  $url = $uri->as_string;

  # Setup UserAgent
  my $ua = LWP::UserAgent->new(
    timeout => $api->{timeout},
    max_redirect => $MAX_REDIRECTS,
    agent   => 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
  );

  # Forward headers
  my $referrer = request->header('Referer');
  $ua->default_header('Referer' => $referrer) if $referrer;

  # Add browser-like headers
  $ua->default_header(
    'Accept' => 'text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7',
    'Accept-Language' => 'en-US,en;q=0.9',
    'Accept-Encoding' => HTTP::Message::decodable(),
    'Connection' => 'keep-alive',
    'Sec-Ch-Ua' => '"Not_A Brand";v="8", "Chromium";v="120", "Google Chrome";v="120"',
    'Sec-Ch-Ua-Mobile' => '?0',
    'Sec-Ch-Ua-Platform' => '"Windows"',
    'Sec-Fetch-Dest' => 'document',
    'Sec-Fetch-Mode' => 'navigate',
    'Sec-Fetch-Site' => 'none',
    'Sec-Fetch-User' => '?1',
    'Upgrade-Insecure-Requests' => '1',
    'Cache-Control' => 'max-age=0',
  );

  # Make request with error handling
  my $response;
  my $request_error;
  try {
    $response = $ua->get($url);
  } catch {
    my $duration = time() - $start_time;
    log_request($api_name, $params, 'error', $duration);
    $request_error = $_;
  };

  if (defined $request_error) {
    $request_error =~ s/\Q$api_key\E/[redacted]/g;
    warn "Upstream API request failed: $request_error\n";
    my $timed_out = $request_error =~ /timeout|timed?\s*out/i;
    return error_response(
      $timed_out ? 504 : 502,
      $timed_out ? 'Upstream API request timed out' : 'Failed to connect to upstream API',
    );
  }

  # Preserve the upstream representation when possible. If decoding fails,
  # use the original content and retain its content-encoding metadata.
  my $content = $response->content;
  my $content_decoded = 0;
  if ($response->header('Content-Encoding')) {
    try {
      my $decoded_content = $response->decoded_content(raise_error => 1);
      if (defined $decoded_content) {
        $content = $decoded_content;
        $content_decoded = 1;
      }
    } catch {
      # The original body and encoding headers remain available as a fallback.
    };
  }

  my $headers = upstream_headers($response, $content_decoded);

  # Cache complete successful responses. Keep the existing policy of fetching
  # upstream errors again rather than caching a transient failure.
  if ($api->{cache}{enabled} && $response->is_success) {
    APIProxy::CachePolicy->store(cache(), $api_name, $cache_key, {
      status  => $response->code,
      content => $content,
      headers => $headers,
    }, $api->{cache});
  }

  my $duration = time() - $start_time;
  my $log_status = $response->is_success
    ? 'success'
    : 'upstream_' . $response->code;
  log_request($api_name, $params, $log_status, $duration);

  return upstream_response($response->code, $content, $headers);
};

get '/:api'  => $api_route;
get '/:api/' => $api_route;

my $preflight = sub {
  my $api = $apis->{route_parameters->get('api')};
  return error_response(404, 'API not found') unless $api;
  return error_response(403, 'Origin is not allowed') unless apply_cors($api);
  return error_response(400, 'Origin is required') unless request->header('Origin');
  return error_response(405, 'Only GET is allowed')
    unless (request->header('Access-Control-Request-Method') // '') eq 'GET';
  my @headers = split /\s*,\s*/, lc(request->header('Access-Control-Request-Headers') // '');
  return error_response(403, 'Request header is not allowed') if grep { $_ ne 'accept' } @headers;
  response_header 'Access-Control-Allow-Methods' => 'GET';
  response_header 'Access-Control-Allow-Headers' => 'Accept';
  status 204;
  return '';
};
options '/:api' => $preflight;
options '/:api/' => $preflight;

sub error_response {
  my ($code, $message) = @_;
  status $code;
  content_type 'application/json';
  response_header 'Cache-Control' => 'no-store';
  return to_json({ error => $message });
}

sub upstream_headers {
  my ($response, $decoded) = @_;

  my %excluded = map { $_ => 1 } qw(
    connection keep-alive proxy-authenticate proxy-authorization proxy-connection
    te trailer transfer-encoding upgrade
  );
  if ($decoded) {
    $excluded{$_} = 1
      for qw(content-encoding content-length content-md5 digest content-digest repr-digest);
  }

  my $connection = $response->header('Connection') // '';
  $excluded{lc $_} = 1 for grep { length } split /\s*,\s*/, $connection;

  my @headers;
  $response->headers->scan(sub {
    my ($name, $value) = @_;
    return if $excluded{lc $name};
    return if $name =~ /\AAccess-Control-/i;
    push @headers, [ $name, $value ];
  });

  return \@headers;
}

sub upstream_response {
  my ($upstream_status, $content, $headers) = @_;
  status $upstream_status;

  my %seen_headers;
  for my $header (@{ $headers || [] }) {
    my ($name, $value) = @$header;
    if (lc($name) eq 'vary' && response->header('Vary')) {
      $value = response->header('Vary') . ', ' . $value;
    }
    my $normalized_name = lc $name;
    if ($seen_headers{$normalized_name}++) {
      push_response_header $name => $value;
    } else {
      response_header $name => $value;
    }
  }
  return $content;
}

true;
