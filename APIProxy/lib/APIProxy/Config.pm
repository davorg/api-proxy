package APIProxy::Config;
use strict;
use warnings;
use URI;
use YAML ();

sub _fail { die "API configuration: $_[0]\n" }
sub _map {
    my ($value, $where) = @_;
    _fail("$where must be a mapping") unless ref($value) eq 'HASH';
    return $value;
}
sub _keys {
    my ($value, $where, @allowed) = @_;
    _map($value, $where);
    my %allowed = map { $_ => 1 } @allowed;
    _fail("$where has unknown setting '$_'") for grep { !$allowed{$_} } sort keys %$value;
}
sub _scalar {
    my ($value, $where) = @_;
    _fail("$where must be a nonempty scalar") if !defined($value) || ref($value) || "$value" !~ /\S/;
    return "$value";
}
sub _bool {
    my ($value, $where) = @_;
    _fail("$where must be true or false") if !defined($value) || ref($value);
    return 1 if "$value" eq '1' || "$value" eq 'true';
    return 0 if "$value" eq '0' || "$value" eq 'false';
    _fail("$where must be true or false");
}
sub _integer {
    my ($value, $where, $positive) = @_;
    _fail("$where must be an integer")
        if !defined($value) || ref($value) || "$value" !~ /\A-?\d+\z/
        || length("$value") > 16 || abs($value) > 9_007_199_254_740_991;
    _fail("$where must be positive") if $positive && $value < 1;
    return 0 + $value;
}
sub _name {
    my ($name, $where) = @_;
    _fail("$where has an invalid name") unless $name =~ /\A[a-zA-Z][a-zA-Z0-9_]*\z/;
}

sub load_file {
    my ($class, $file) = @_;
    my $data = YAML::LoadFile($file);
    return $class->compile($data);
}

sub _settings {
    my ($input, $base, $where) = @_;
    my %out = %$base;
    $out{timeout} = _integer($input->{timeout}, "$where.timeout", 1) if exists $input->{timeout};
    $out{reject_unknown_params} = _bool($input->{reject_unknown_params}, "$where.reject_unknown_params")
        if exists $input->{reject_unknown_params};
    if (exists $input->{cache}) {
        my $cache = $input->{cache};
        _keys($cache, "$where.cache", qw(enabled ttl_seconds max_entries));
        $out{cache} = { %{ $base->{cache} }, %$cache };
        $out{cache}{enabled} = _bool($out{cache}{enabled}, "$where.cache.enabled");
        $out{cache}{$_} = _integer($out{cache}{$_}, "$where.cache.$_", 1)
            for qw(ttl_seconds max_entries);
    }
    if (exists $input->{rate_limits}) {
        my $limits = $input->{rate_limits};
        _keys($limits, "$where.rate_limits", qw(per_ip upstream));
        $out{rate_limits} = { %{ $base->{rate_limits} } };
        for my $scope (keys %$limits) {
            my $limit = $limits->{$scope};
            if (!ref($limit)) {
                _fail("$where.rate_limits.$scope must be a mapping or false")
                    if _bool($limit, "$where.rate_limits.$scope");
                delete $out{rate_limits}{$scope};
                next;
            }
            _keys($limit, "$where.rate_limits.$scope", qw(requests window_seconds));
            $out{rate_limits}{$scope} = {
                map { $_ => _integer($limit->{$_}, "$where.rate_limits.$scope.$_", 1) }
                    qw(requests window_seconds)
            };
        }
    }
    if (exists $input->{cors}) {
        _keys($input->{cors}, "$where.cors", qw(allowed_origins));
        my $origins = $input->{cors}{allowed_origins};
        _fail("$where.cors.allowed_origins must be a list") unless ref($origins) eq 'ARRAY';
        my %seen;
        for my $origin (@$origins) {
            _scalar($origin, "$where.cors.allowed_origins");
            if ($origin ne '*') {
                my $uri = URI->new($origin);
                _fail("$where.cors contains an invalid origin")
                    unless ($uri->scheme // '') =~ /\Ahttps?\z/ && $uri->can('host') && $uri->host
                    && !defined($uri->userinfo) && !defined($uri->query) && !defined($uri->fragment)
                    && $uri->path eq ''
                    && $uri->canonical->scheme . '://' . $uri->canonical->authority eq $origin;
            }
            _fail("$where.cors contains a duplicate origin") if $seen{$origin}++;
        }
        _fail("$where.cors cannot mix '*' with other origins") if $seen{'*'} && @$origins > 1;
        $out{cors} = { allowed_origins => [ @$origins ] };
    }
    return \%out;
}

sub compile {
    my ($class, $data) = @_;
    _keys($data, 'root', qw(schema_version defaults apis));
    _fail('schema_version must be 2') unless defined($data->{schema_version})
        && !ref($data->{schema_version}) && "$data->{schema_version}" eq '2';
    my $defaults = $data->{defaults} // {};
    _keys($defaults, 'defaults', qw(timeout reject_unknown_params cache rate_limits cors));
    my $base = _settings($defaults, {
        timeout => 30, reject_unknown_params => 1,
        cache => { enabled => 1, ttl_seconds => 300, max_entries => 1000 },
        rate_limits => {}, cors => { allowed_origins => [] },
    }, 'defaults');
    my $apis = _map($data->{apis}, 'apis');
    _fail('apis must contain at least one API') unless keys %$apis;
    my %compiled;
    for my $name (sort keys %$apis) {
        _name($name, 'API');
        my $api = $apis->{$name};
        my $where = "apis.$name";
        _keys($api, $where, qw(url key params fixed_params timeout reject_unknown_params cache rate_limits cors));
        my $out = _settings($api, $base, $where);
        $out->{url} = _scalar($api->{url}, "$where.url");
        $out->{key} = _scalar($api->{key}, "$where.key");
        _fail("$where.key must name an environment variable") unless $out->{key} =~ /\A[A-Z_][A-Z0-9_]*\z/;
        my $uri = URI->new($out->{url});
        _fail("$where.url must be a fixed HTTPS URL without credentials or fragment")
            unless ($uri->scheme // '') eq 'https' && $uri->can('host') && $uri->host
            && !defined($uri->userinfo) && !defined($uri->fragment);
        my @query = $uri->query_form;
        my (%url_params, $placeholders);
        $placeholders = 0;
        while (@query) {
            my ($key, $value) = splice @query, 0, 2;
            _fail("$where.url contains duplicate query parameters") if $url_params{$key}++;
            ++$placeholders if defined($value) && $value eq 'KEY_HERE';
        }
        my $count = () = $out->{url} =~ /KEY_HERE/g;
        _fail("$where.url needs exactly one KEY_HERE query value") unless $count == 1 && $placeholders == 1;

        my $fixed = $api->{fixed_params} // {};
        _map($fixed, "$where.fixed_params");
        $out->{fixed_params} = {};
        my $params = _map($api->{params}, "$where.params");
        for my $param (sort keys %$fixed, sort keys %$params) {
            _name($param, "$where parameter");
            _fail("$where parameter '$param' conflicts with the upstream URL") if $url_params{$param};
        }
        for my $param (keys %$fixed) {
            _fail("$where parameter '$param' is both fixed and variable") if exists $params->{$param};
            $out->{fixed_params}{$param} = _scalar($fixed->{$param}, "$where.fixed_params.$param");
        }
        $out->{params} = {};
        for my $param (sort keys %$params) {
            my $rule = $params->{$param};
            my $rule_where = "$where.params.$param";
            _keys($rule, $rule_where, qw(type required trim max_length min max enum default));
            my %rule = %$rule;
            _fail("$rule_where.type must be string or integer")
                unless defined($rule{type}) && !ref($rule{type}) && $rule{type} =~ /\A(?:string|integer)\z/;
            $rule{required} = exists($rule{required}) ? _bool($rule{required}, "$rule_where.required") : 0;
            $rule{trim} = exists($rule{trim}) ? _bool($rule{trim}, "$rule_where.trim") : 0;
            $rule{max_length} = _integer($rule{max_length}, "$rule_where.max_length", 1) if exists $rule{max_length};
            for my $bound (qw(min max)) {
                next unless exists $rule{$bound};
                _fail("$rule_where.$bound is only valid for integers") unless $rule{type} eq 'integer';
                $rule{$bound} = _integer($rule{$bound}, "$rule_where.$bound", 0);
            }
            _fail("$rule_where.min exceeds max") if exists($rule{min}) && exists($rule{max}) && $rule{min} > $rule{max};
            if (exists $rule{enum}) {
                _fail("$rule_where.enum must be a nonempty list") unless ref($rule{enum}) eq 'ARRAY' && @{ $rule{enum} };
                my %seen;
                my %without_enum = %rule;
                delete $without_enum{enum};
                my @enum;
                for my $value (@{ $rule{enum} }) {
                    my ($normal, $error) = _value($param, $value, \%without_enum);
                    _fail("$rule_where.enum: $error") if $error;
                    _fail("$rule_where.enum has duplicate values") if $seen{$normal}++;
                    push @enum, $normal;
                }
                $rule{enum} = \@enum;
            }
            if (exists $rule{default}) {
                my ($value, $error) = _value($param, $rule{default}, \%rule);
                _fail("$rule_where.default: $error") if $error;
                $rule{default} = $value;
            }
            $out->{params}{$param} = \%rule;
        }
        $compiled{$name} = $out;
    }
    my %key_budgets;
    for my $name (sort keys %compiled) {
        my $api = $compiled{$name};
        my $budget = $api->{rate_limits}{upstream};
        my $signature = $budget ? join(':', @$budget{qw(requests window_seconds)}) : 'disabled';
        _fail("APIs sharing key '$api->{key}' must share the same upstream rate policy")
            if exists($key_budgets{$api->{key}}) && $key_budgets{$api->{key}} ne $signature;
        $key_budgets{$api->{key}} = $signature;
    }
    return \%compiled;
}

sub _value {
    my ($name, $value, $rule) = @_;
    return (undef, "Invalid '$name' parameter") if !defined($value) || ref($value);
    $value = "$value";
    $value =~ s/\A\s+|\s+\z//g if $rule->{trim};
    return (undef, "Invalid '$name' parameter") unless $value =~ /\S/;
    return (undef, "'$name' parameter is too long") if exists($rule->{max_length}) && length($value) > $rule->{max_length};
    if ($rule->{type} eq 'integer') {
        return (undef, "'$name' must be an integer")
            unless $value =~ /\A-?\d+\z/ && length($value) <= 16 && abs($value) <= 9_007_199_254_740_991;
        $value = 0 + $value;
        return (undef, "'$name' is out of range") if exists($rule->{min}) && $value < $rule->{min}
            || exists($rule->{max}) && $value > $rule->{max};
    }
    return (undef, "Unsupported '$name' parameter") if exists($rule->{enum})
        && !grep { "$_" eq "$value" } @{ $rule->{enum} };
    return ("$value", undef);
}

# The caller supplies a name => [values] mapping, preserving duplicate keys.
sub validate_params {
    my ($class, $api, $input) = @_;
    my %out = %{ $api->{fixed_params} };
    for my $name (sort keys %$input) {
        return (undef, "Duplicate '$name' parameter") unless @{ $input->{$name} } == 1;
        if (exists $api->{fixed_params}{$name}) {
            return (undef, "Cannot override '$name' parameter") unless defined($input->{$name}[0])
                && $input->{$name}[0] eq $api->{fixed_params}{$name};
        } elsif (!exists $api->{params}{$name} && $api->{reject_unknown_params}) {
            return (undef, 'Unexpected query parameter');
        }
    }
    for my $name (sort keys %{ $api->{params} }) {
        my $rule = $api->{params}{$name};
        my $value;
        if (exists $input->{$name}) {
            $value = $input->{$name}[0];
        } elsif (exists $rule->{default}) {
            $value = $rule->{default};
        } else {
            return (undef, "Missing '$name' parameter") if $rule->{required};
            next;
        }
        my ($normal, $error) = _value($name, $value, $rule);
        return (undef, $error) if $error;
        $out{$name} = $normal;
    }
    return (\%out, undef);
}

1;
