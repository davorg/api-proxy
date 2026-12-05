use strict;
use warnings;
use Test::More;
use Storable qw(dclone);
use FindBin;
use YAML ();
use APIProxy::Config;

my $source = YAML::LoadFile("$FindBin::Bin/../apis.yml");
my $apis = APIProxy::Config->compile($source);
is_deeply([sort keys %$apis], [qw(gmap_search lastfm)], 'Only API entries become routes');
is($apis->{lastfm}{cache}{ttl_seconds}, 300, 'Cache TTL is inherited');
is($apis->{lastfm}{rate_limits}{upstream}{requests}, 120, 'Upstream budget is inherited');

sub input { return { map { $_ => [ $_[0]{$_} ] } keys %{ $_[0] } } }
my $base = { method => 'user.gettopartists', user => 'davorg', period => '7day', limit => '10', format => 'json' };
my ($params, $error) = APIProxy::Config->validate_params($apis->{lastfm}, input($base));
ok(!$error, 'Existing Last 10 request is accepted');
is_deeply($params, $base, 'Existing values are preserved');
for my $period (qw(7day 1month 3month 6month 12month overall)) {
    my ($valid, $failure) = APIProxy::Config->validate_params($apis->{lastfm}, input({%$base, period => $period, limit => 1000}));
    ok(!$failure && $valid->{limit} eq '1000', "Last Live supports $period / 1000");
}
($params, $error) = APIProxy::Config->validate_params($apis->{lastfm}, input({ user => '  davorg  ', period => '7day', limit => '0010' }));
ok(!$error, 'Fixed values may be omitted');
is($params->{method}, 'user.gettopartists', 'Fixed method is supplied');
is($params->{format}, 'json', 'Fixed format is supplied');
is($params->{user}, 'davorg', 'Username is trimmed');
is($params->{limit}, '10', 'Integer is canonicalised for caching');

for my $change (
    { method => 'user.getinfo' }, { format => 'xml' }, { period => 'forever' },
    { limit => 0 }, { limit => 1001 }, { limit => '1.5' }, { limit => '1e2' },
    { limit => '9' x 50 }, { user => ' ' }, { user => 'x' x 101 },
    { api_key => 'caller-supplied' }, { page => 2 },
) {
    my ($valid, $failure) = APIProxy::Config->validate_params($apis->{lastfm}, input({%$base, %$change}));
    ok(!$valid && $failure, 'Rejects unsupported or out-of-range request');
}
my $duplicate = input($base);
$duplicate->{method} = ['user.gettopartists', 'user.getinfo'];
($params, $error) = APIProxy::Config->validate_params($apis->{lastfm}, $duplicate);
like($error, qr/Duplicate/, 'Parameter pollution is rejected');
($params, $error) = APIProxy::Config->validate_params($apis->{gmap_search}, {q => ['AT&T C++']});
is($params->{q}, 'AT&T C++', 'Maps search text is not normalised destructively');
($params, $error) = APIProxy::Config->validate_params($apis->{gmap_search}, {q => ['0']});
ok(!$error && $params->{q} eq '0', 'Zero remains a valid search');

my @bad_configs = (
    sub { $_[0]{schema_version} = 1 },
    sub { $_[0]{typo} = 1 },
    sub { $_[0]{defaults}{cache}{ttl_second} = 20 },
    sub { $_[0]{defaults}{cache}{max_entries} = 0 },
    sub { $_[0]{defaults}{cache}{enabled} = 'perhaps' },
    sub { $_[0]{defaults}{rate_limits}{upstream}{requests} = -1 },
    sub { $_[0]{defaults}{rate_limits}{upstream}{typo} = 1 },
    sub { $_[0]{apis}{lastfm}{params}{limit}{max} = 0 },
    sub { $_[0]{apis}{lastfm}{params}{user}{min} = 1 },
    sub { $_[0]{apis}{lastfm}{params}{user}{type} = 'strnig' },
    sub { $_[0]{apis}{lastfm}{params}{user}{required} = 'yes' },
    sub { $_[0]{apis}{lastfm}{params}{period}{enum} = [] },
    sub { $_[0]{apis}{lastfm}{params}{period}{enum} = ['7day', '7day'] },
    sub { $_[0]{apis}{lastfm}{params}{period}{default} = 'invalid' },
    sub { $_[0]{apis}{lastfm}{fixed_params}{limit} = 5 },
    sub { $_[0]{apis}{lastfm}{params}{api_key} = { type => 'string' } },
    sub { $_[0]{apis}{lastfm}{url} = 'http://example.com/?key=KEY_HERE' },
    sub { $_[0]{apis}{lastfm}{url} = 'https://KEY_HERE.example.com/' },
    sub { $_[0]{apis}{lastfm}{url} = 'https://example.com/?key=KEY_HERE&key=other' },
    sub { $_[0]{apis}{lastfm}{url} = 'https://user:pass@example.com/?key=KEY_HERE' },
    sub { $_[0]{apis}{lastfm}{cors}{allowed_origins} = ['https://davorg.dev/path'] },
    sub { $_[0]{apis}{lastfm}{cors}{allowed_origins} = ['*', 'https://davorg.dev'] },
    sub { $_[0]{apis}{lastfm}{cors}{allow_origins} = ['*'] },
    sub { $_[0]{apis}{lastfm}{key} = 'not a variable' },
);
for my $modify (@bad_configs) {
    my $config = dclone($source);
    $modify->($config);
    my $ok = eval { APIProxy::Config->compile($config); 1 };
    ok(!$ok, 'Invalid or misspelled configuration fails at startup');
    like($@, qr/API configuration:/, 'Failure explains configuration context');
}

my $config = dclone($source);
$config->{apis}{lastfm}{cache}{enabled} = 'false';
$config->{apis}{lastfm}{timeout} = 12;
$config->{apis}{lastfm}{rate_limits}{per_ip} = 'false';
$config->{apis}{lastfm}{params}{period}{default} = '7day';
my $custom = APIProxy::Config->compile($config);
ok(!$custom->{lastfm}{cache}{enabled}, 'Cache can be disabled per API');
ok(!$custom->{lastfm}{rate_limits}{per_ip}, 'One rate policy can be disabled');
is($custom->{lastfm}{timeout}, 12, 'Timeout can be overridden');
is($custom->{gmap_search}{timeout}, 30, 'Overrides do not mutate defaults');
($params, $error) = APIProxy::Config->validate_params($custom->{lastfm}, {user => ['davorg'], limit => ['10']});
is($params->{period}, '7day', 'Validated parameter defaults are applied');

$config = dclone($source);
$config->{apis}{second_lastfm} = dclone($config->{apis}{lastfm});
$config->{apis}{second_lastfm}{rate_limits}{upstream}{requests} = 10000;
ok(!eval { APIProxy::Config->compile($config); 1 }, 'Aliases cannot give the same credential inconsistent budgets');
done_testing;
