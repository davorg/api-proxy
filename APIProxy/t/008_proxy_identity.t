use strict;
use warnings;
use Test::More;
use Plack::Test;
use HTTP::Request::Common;
use HTTP::Response;

local $ENV{APIPROXY_TRUSTED_PROXY_HOPS} = 2;
local $ENV{GOOGLE_MAPS_API_KEY} = 'identity-test-only';
require APIProxy;
APIProxy::set(logger => 'null', log => 'error');
my @identities;
{
    no warnings 'redefine';
    local *APIProxy::RateLimiter::check = sub {
        push @identities, $_[2] if $_[1] eq 'per_ip';
        return {allowed => 1};
    };
    local *LWP::UserAgent::request = sub { BAIL_OUT('Unexpected network access') };
    local *LWP::UserAgent::get = sub { return HTTP::Response->new(200, 'OK', [], 'fixture') };
    my $client = Plack::Test->create(APIProxy->to_app);
    $client->request(GET '/gmap_search?q=Perl', 'X-Forwarded-For' => 'spoofed, 198.51.100.10, 10.0.0.1');
    is($identities[-1], 'gmap_search:198.51.100.10', 'Trusted hop count selects from the right');
    $client->request(GET '/gmap_search?q=Perl', 'X-Forwarded-For' => 'different, 198.51.100.10, 10.0.0.1');
    is($identities[-1], $identities[-2], 'Spoofing the untrusted prefix cannot change identity');
    $client->request(GET '/gmap_search?q=Perl');
    my $peer = $identities[-1];
    $client->request(GET '/gmap_search?q=Perl', 'X-Forwarded-For' => 'not-an-ip, 10.0.0.1');
    is($identities[-1], $peer, 'Invalid selected address falls back to socket peer');
    $client->request(GET '/gmap_search?q=Perl', 'X-Forwarded-For' => '198.51.100.99');
    is($identities[-1], $peer, 'Short chain falls back to socket peer');
    $client->request(GET '/gmap_search?q=Perl', 'X-Forwarded-For' => '2001:db8::1, 10.0.0.1');
    is($identities[-1], 'gmap_search:2001:db8::1', 'Valid IPv6 address is supported');
}
done_testing;
