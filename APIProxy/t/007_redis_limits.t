use strict;
use warnings;
use Test::More;
use APIProxy::RateLimiter;

plan skip_all => 'Set APIPROXY_TEST_REDIS_SERVER to run shared-counter integration tests'
    unless $ENV{APIPROXY_TEST_REDIS_SERVER};
local $ENV{APIPROXY_RATE_REDIS_SERVER} = $ENV{APIPROXY_TEST_REDIS_SERVER};
local $ENV{APIPROXY_RATE_NAMESPACE} = "api-proxy-test-$$-" . time;
my $first = APIProxy::RateLimiter->new;
my $second = APIProxy::RateLimiter->new;
my $policy = {requests => 2, window_seconds => 60};
ok($first->check('upstream', 'shared', $policy)->{allowed}, 'First client is admitted');
ok($second->check('upstream', 'shared', $policy)->{allowed}, 'Another client consumes the same budget');
my $blocked = $first->check('upstream', 'shared', $policy);
ok(!$blocked->{allowed}, 'Third request is blocked across clients');
ok($blocked->{retry_after} >= 1 && $blocked->{retry_after} <= 60, 'Backend supplies remaining window');
ok($second->check('upstream', 'other', $policy)->{allowed}, 'Other credentials get a separate budget');

my @children;
for (1..8) {
    my $pid = fork();
    die "Cannot fork: $!" unless defined $pid;
    if (!$pid) {
        # The object was already connected above: it must reconnect after fork.
        my $result = eval { $first->check('upstream', 'parallel', { requests => 3, window_seconds => 60 }) };
        require POSIX;
        POSIX::_exit(!$result ? 2 : $result->{allowed} ? 0 : 1);
    }
    push @children, $pid;
}
my ($allowed, $denied, $errors) = (0, 0, 0);
for my $pid (@children) {
    waitpid($pid, 0);
    my $status = $? >> 8;
    $status == 0 ? ++$allowed : $status == 1 ? ++$denied : ++$errors;
}
is($allowed, 3, 'Atomic counter admits exactly three parallel processes');
is($denied, 5, 'Other parallel requests are rejected');
is($errors, 0, 'Forked clients reconnect successfully');

my $short = {requests => 1, window_seconds => 1};
ok($first->check('upstream', 'expiry', $short)->{allowed}, 'New short window starts');
ok(!$second->check('upstream', 'expiry', $short)->{allowed}, 'Short window is enforced');
select undef, undef, undef, 1.1;
ok($second->check('upstream', 'expiry', $short)->{allowed}, 'Budget resets after Redis expiry');
done_testing;
