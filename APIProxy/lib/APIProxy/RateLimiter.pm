package APIProxy::RateLimiter;
use strict;
use warnings;
use Digest::SHA qw(sha256_hex);

# Check, increment and expiry are atomic across all processes/instances.
# A window starts with its first admitted request; rejected calls do not extend it.
my $SCRIPT = <<'LUA';
local count = tonumber(redis.call('GET', KEYS[1]) or '0')
local ttl = redis.call('TTL', KEYS[1])
if count > 0 and ttl < 0 then
    redis.call('EXPIRE', KEYS[1], ARGV[2])
    ttl = tonumber(ARGV[2])
end
if count >= tonumber(ARGV[1]) then
    return {0, math.max(ttl, 1)}
end
local next_count = redis.call('INCR', KEYS[1])
if next_count == 1 then redis.call('EXPIRE', KEYS[1], ARGV[2]) end
return {1, 0}
LUA

sub new { bless {}, shift }

sub _redis {
    my ($self) = @_;
    if (!$self->{redis} || ($self->{pid} // 0) != $$) {
        my $server = $ENV{APIPROXY_RATE_REDIS_SERVER}
            or die "APIPROXY_RATE_REDIS_SERVER is required for configured rate limits\n";
        require Redis;
        my %options = (
            server => $server, cnx_timeout => 1, read_timeout => 1,
            write_timeout => 1, reconnect => 0,
        );
        $options{password} = $ENV{APIPROXY_RATE_REDIS_PASSWORD} if length($ENV{APIPROXY_RATE_REDIS_PASSWORD} // '');
        if (($ENV{APIPROXY_RATE_REDIS_TLS} // '') eq '1') {
            $options{ssl} = 1;
            $options{SSL_verify_mode} = 1;
        }
        $self->{redis} = Redis->new(%options);
        $self->{pid} = $$;
    }
    return $self->{redis};
}

sub check {
    my ($self, $scope, $identity, $policy) = @_;
    return { allowed => 1 } unless $policy;
    my $namespace = $ENV{APIPROXY_RATE_NAMESPACE} // 'api-proxy';
    my $key = $namespace . ':rate:' . sha256_hex(join "\0", $scope, $identity, $policy->{window_seconds});
    my $result;
    my $ok = eval {
        $result = $self->_redis->eval($SCRIPT, 1, $key, $policy->{requests}, $policy->{window_seconds});
        die "Invalid rate limit backend response\n" unless ref($result) eq 'ARRAY' && @$result == 2
            && defined($result->[0]) && $result->[0] =~ /\A[01]\z/
            && defined($result->[1]) && $result->[1] =~ /\A\d+\z/;
        1;
    };
    unless ($ok) {
        delete $self->{redis};
        die "Rate limit backend unavailable\n";
    }
    return { allowed => 0 + $result->[0], retry_after => 0 + $result->[1] };
}

1;
