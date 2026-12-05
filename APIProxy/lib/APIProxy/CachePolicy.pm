package APIProxy::CachePolicy;
use strict;
use warnings;
use URI::Escape qw(uri_escape_utf8);

sub store {
    my ($class, $cache, $api_name, $key, $value, $policy) = @_;
    my $prefix = uri_escape_utf8($api_name) . ':';
    my @live;
    for my $candidate ($cache->get_keys) {
        next unless index($candidate, $prefix) == 0;
        my $object = $cache->get_object($candidate);
        if ($object && !$object->is_expired) {
            push @live, [ $candidate, $object->created_at ];
        } else {
            $cache->remove($candidate);
        }
    }
    # Evict the oldest insertion first. The default cache is private to each
    # single-threaded worker, so this bounds entries there, not globally.
    @live = sort { $a->[1] <=> $b->[1] || $a->[0] cmp $b->[0] } @live;
    @live = grep { $_->[0] ne $key } @live;
    while (@live >= $policy->{max_entries}) {
        $cache->remove(shift(@live)->[0]);
    }
    $cache->set($key, $value, $policy->{ttl_seconds});
}

1;
