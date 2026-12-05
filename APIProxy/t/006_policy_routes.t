use strict;
use warnings;
use Test::More;
use FindBin;
use File::Temp qw(tempfile);
use YAML ();
use Plack::Test;
use HTTP::Request::Common;
use HTTP::Response;
use URI;
use CHI;

local $ENV{DANCER_CONFDIR} = "$FindBin::Bin/..";
local $ENV{GOOGLE_MAPS_API_KEY} = 'maps-test-only';
local $ENV{LASTFM_API_KEY} = 'lastfm-test-only';
local $ENV{APIPROXY_TRUSTED_PROXY_HOPS} = 0;
my $config = YAML::LoadFile("$FindBin::Bin/../apis.yml");
$config->{defaults}{rate_limits}{per_ip}{requests} = 5;
$config->{defaults}{rate_limits}{upstream}{requests} = 2;
$config->{apis}{lastfm}{cache} = { max_entries => 2, ttl_seconds => 10 };
my ($fh, $file) = tempfile(UNLINK => 1);
print {$fh} YAML::Dump($config);
close $fh;
local $ENV{APIPROXY_APIS_FILE} = $file;
require APIProxy;
APIProxy::set(logger => 'null', log => 'error');

my @urls;
my @limits;
my %counts;
my $mode = 'allow';
my $fixture = HTTP::Response->new(200, 'OK', [
    'Content-Type' => 'application/json', 'Access-Control-Allow-Origin' => '*',
    'Access-Control-Allow-Credentials' => 'true', 'Vary' => 'Accept-Encoding',
], '{"topartists":{"artist":[]}}');
my $real_check = APIProxy::RateLimiter->can('check');

sub url {
    my (%extra) = @_;
    my $uri = URI->new('/lastfm');
    my %params = (user => 'davorg', period => '7day', limit => 10, %extra);
    $uri->query_form(%params);
    return "$uri";
}
sub reset_state {
    APIProxy::cache()->clear;
    @urls = (); @limits = (); %counts = (); $mode = 'allow';
}

{
    no warnings 'redefine';
    local *LWP::UserAgent::request = sub { BAIL_OUT('Unexpected network access') };
    local *LWP::UserAgent::get = sub { push @urls, $_[1]; return $fixture->clone };
    local *APIProxy::RateLimiter::check = sub {
        my ($self, $scope, $identity, $policy) = @_;
        push @limits, [$scope, $identity];
        return $real_check->(@_) if $mode eq 'real';
        die 'backend failure' if $mode eq 'fail' || ($mode eq 'fail_upstream' && $scope eq 'upstream');
        return { allowed => 1 } if $mode ne 'count';
        my $key = "$scope:$identity";
        return { allowed => 0, retry_after => 17 } if ($counts{$key} // 0) >= $policy->{requests};
        ++$counts{$key};
        return { allowed => 1 };
    };
    my $client = Plack::Test->create(APIProxy->to_app);

    subtest 'invalid requests never reach the cache or limiter or upstream' => sub {
        reset_state();
        for my $path (
            '/lastfm', url(method => 'user.getinfo'), url(format => 'xml'),
            url(period => 'forever'), url(limit => 1001), url(limit => 0),
            url(limit => '1e2'), url(user => ' '), url(user => 'x' x 101),
            url(api_key => 'override'), url(page => 2), url() . '&user=someone_else',
        ) {
            is($client->request(GET $path)->code, 400, 'Invalid query rejected');
        }
        is($client->request(GET '/unknown_api')->code, 404, 'Unknown route rejected');
        is($client->request(GET '/lastfm?user=' . ('a' x 8200))->code, 414, 'Query length is bounded');
        is(scalar @urls, 0, 'No upstream traffic');
        is(scalar @limits, 0, 'No limiter calls for invalid input');
    };

    subtest 'fixed values preserve old clients and canonical requests share cache' => sub {
        reset_state();
        my $first = $client->request(GET url(method => 'user.gettopartists', format => 'json'), Origin => 'https://davorg.dev');
        is($first->code, 200, 'Existing frontend contract succeeds');
        my $second = $client->request(GET url(user => '  davorg  ', limit => '0010'), Origin => 'https://davorg.dev');
        is($second->code, 200, 'Normalised request succeeds');
        is(scalar @urls, 1, 'Same canonical query uses the cache');
        my %query = URI->new($urls[0])->query_form;
        is_deeply(\%query, {
            api_key => 'lastfm-test-only', user => 'davorg', period => '7day',
            limit => 10, format => 'json', method => 'user.gettopartists',
        }, 'Only approved values and the server key reach upstream');
        is_deeply([map { $_->[0] } @limits], [qw(per_ip upstream per_ip)], 'Cache hits consume only the caller allowance');
        for my $response ($first, $second) {
            is($response->header('Access-Control-Allow-Origin'), 'https://davorg.dev', 'Configured CORS survives fresh/cached upstream wildcard');
            ok(!$response->header('Access-Control-Allow-Credentials'), 'Upstream credential permission is not forwarded');
            like($response->header('Vary'), qr/Origin/, 'Response varies by requesting origin');
            like($response->header('Vary'), qr/Accept-Encoding/, 'Upstream Vary is retained');
        }
        my $no_origin = $client->request(GET url());
        is($no_origin->code, 200, 'Clients without Origin can use the public API');
        ok(!$no_origin->header('Access-Control-Allow-Origin'), 'Cached response does not leak another caller CORS headers');
    };

    subtest 'caller limits apply even to cache hits' => sub {
        reset_state(); $mode = 'count';
        for (1..5) { is($client->request(GET url())->code, 200, 'Allowed request'); }
        my $blocked = $client->request(GET url(), Origin => 'https://davorg.dev');
        is($blocked->code, 429, 'Sixth request is throttled');
        is($blocked->header('Retry-After'), 17, 'Retry delay is returned');
        is($blocked->header('Cache-Control'), 'no-store', 'Throttle response must not be cached');
        is($blocked->header('Access-Control-Allow-Origin'), 'https://davorg.dev', 'Browser can read throttle error');
        is(scalar @urls, 1, 'Only the initial miss called upstream');
    };

    subtest 'upstream budget blocks new fetches but allows cached responses' => sub {
        reset_state(); $mode = 'count';
        is($client->request(GET url(user => 'one'))->code, 200, 'First miss succeeds');
        is($client->request(GET url(user => 'two'))->code, 200, 'Second miss succeeds');
        is($client->request(GET url(user => 'three'))->code, 429, 'Third miss is blocked');
        is(scalar @urls, 2, 'Blocked request makes no HTTP call');
        is($client->request(GET url(user => 'one'))->code, 200, 'Warm chart still works after upstream budget exhausted');
        is_deeply([map { $_->[1] } grep { $_->[0] eq 'upstream' } @limits], [('LASTFM_API_KEY') x 3], 'Budget is keyed by credential name');
    };

    subtest 'limiter failure never bypasses configured limits' => sub {
        for my $failure (qw(fail fail_upstream real)) {
            reset_state(); $mode = $failure;
            local $ENV{APIPROXY_RATE_REDIS_SERVER};
            my $res = $client->request(GET url());
            is($res->code, 503, "$failure fails closed");
            is(scalar @urls, 0, 'No upstream call while limiter is unavailable');
            unlike($res->content, qr/password|Redis\.pm|test-only/, 'Response contains no backend details or secrets');
        }
    };

    subtest 'origin policy and preflight do not rely on Referer' => sub {
        reset_state();
        my $bad = $client->request(GET url(), Origin => 'https://other.example', Referer => 'https://davorg.dev/last10/');
        is($bad->code, 403, 'A good Referer does not override a disallowed Origin');
        ok(!$bad->header('Access-Control-Allow-Origin'), 'Rejected origin receives no permission');
        is(scalar @urls, 0, 'Disallowed origin does not trigger upstream traffic');
        my $preflight = $client->request(HTTP::Request->new(OPTIONS => '/lastfm', [
            Origin => 'https://davorg.dev', 'Access-Control-Request-Method' => 'GET',
            'Access-Control-Request-Headers' => 'accept',
        ]));
        is($preflight->code, 204, 'Approved preflight succeeds');
        is($preflight->header('Access-Control-Allow-Methods'), 'GET', 'Only GET is advertised');
        my $unsupported = $client->request(HTTP::Request->new(OPTIONS => '/lastfm', [
            Origin => 'https://davorg.dev', 'Access-Control-Request-Method' => 'POST',
        ]));
        is($unsupported->code, 405, 'Write preflight is rejected');
        is(scalar @limits, 0, 'Preflight consumes no limiter allowance');
        is($client->request(GET '/gmap_search?q=Perl', Origin => 'https://other.example')->header('Access-Control-Allow-Origin'), '*', 'Maps retains its configured wildcard policy');
    };

    subtest 'untrusted forwarded IP values cannot evade the caller bucket' => sub {
        reset_state();
        $client->request(GET url(), 'X-Forwarded-For' => '198.51.100.10');
        $client->request(GET url(), 'X-Forwarded-For' => '198.51.100.20');
        my @identities = map { $_->[1] } grep { $_->[0] eq 'per_ip' } @limits;
        is($identities[0], $identities[1], 'Changing forwarded headers does not change the default identity');
    };

    subtest 'provider HTTP failures keep status, body and retry headers' => sub {
        reset_state();
        my $saved = $fixture;
        $fixture = HTTP::Response->new(429, 'Too Many Requests', [
            'Content-Type' => 'application/json', 'Retry-After' => 55,
            'Access-Control-Allow-Origin' => '*',
        ], '{"error":29,"message":"Try later"}');
        my $res = $client->request(GET url(), Origin => 'https://davorg.dev');
        is($res->code, 429, 'Upstream status is preserved');
        is($res->content, $fixture->content, 'Upstream body is preserved');
        is($res->header('Retry-After'), 55, 'Upstream retry delay is preserved');
        is($res->header('Access-Control-Allow-Origin'), 'https://davorg.dev', 'Proxy CORS policy still applies');
        $client->request(GET url());
        is(scalar @urls, 2, 'HTTP failures are not cached');
        $fixture = $saved;
    };

    subtest 'per-worker cache has configurable expiry and bounded cardinality' => sub {
        reset_state();
        local $CHI::Driver::Test_Time = 1_700_000_000;
        for my $user (qw(one two three)) {
            $client->request(GET url(user => $user));
            ++$CHI::Driver::Test_Time;
        }
        my @keys = grep { /^lastfm:/ } APIProxy::cache()->get_keys;
        is(scalar @keys, 2, 'At most two entries are kept for the API');
        $client->request(GET url(user => 'two'));
        is(scalar @urls, 3, 'Retained entry is cached');
        $client->request(GET url(user => 'one'));
        is(scalar @urls, 4, 'Oldest entry was evicted');
        $CHI::Driver::Test_Time += 10;
        $client->request(GET url(user => 'one'));
        is(scalar @urls, 5, 'Configured TTL expires without sleeping');
    };
}
done_testing;
