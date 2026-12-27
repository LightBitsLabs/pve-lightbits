#!/usr/bin/perl
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026-present Lightbits Labs Ltd.
#
# Tests for the ICM (Tech Preview) paths and the namespace UUID check.
#
#  - a namespace with the right subsystem and NSID but another volume's UUID
#    is never matched (two clusters reuse NSIDs; seen live 2026-12-23);
#  - a kernel without the uuid attribute keeps the old (NQN, NSID) match;
#  - through ICM the subsystem NQN and discovery endpoints come from the
#    cluster that holds the volume, not from the storage entry;
#  - the discovery-client seed carries several clusters and loses one at a
#    time;
#  - status is active through ICM, with no capacity;
#  - rollback is refused before Proxmox stops the guest;
#  - token expiry is computed from the JWT.

use strict;
use warnings;
use Test::More;
use FindBin;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use MIME::Base64 qw(encode_base64url);
use JSON qw(encode_json);

use lib "$FindBin::RealBin/stubs";
require "$FindBin::RealBin/../LightbitsPlugin.pm";

my $P     = 'PVE::Storage::Custom::LightbitsPlugin';
my $class = $P;
my $sysblk = tempdir(CLEANUP => 1);
my $devdir = tempdir(CLEANUP => 1);
my $dsc    = tempdir(CLEANUP => 1);
{
    no warnings 'once';
    $PVE::Storage::Custom::LightbitsPlugin::SYS_BLOCK    = $sysblk;
    $PVE::Storage::Custom::LightbitsPlugin::DEV_DIR      = $devdir;
    $PVE::Storage::Custom::LightbitsPlugin::DSC_ROOT_DIR = $dsc;
    $PVE::Storage::Custom::LightbitsPlugin::DSC_CONF_DIR = "$dsc/discovery.d";
}
no warnings 'redefine';
*PVE::Storage::Custom::LightbitsPlugin::_is_block = sub { -e $_[0] };
use warnings 'redefine';

sub wr { my ($f, $c) = @_; make_path($f =~ m{(.*)/[^/]+$}); open(my $fh, '>', $f) or die $!; print $fh $c; close $fh }
sub mk_ns {
    my %a = @_;
    wr("$sysblk/$a{name}/nsid", "$a{nsid}\n");
    wr("$sysblk/$a{name}/device/subsysnqn", "$a{nqn}\n");
    wr("$sysblk/$a{name}/uuid", "$a{uuid}\n") if defined $a{uuid};
    wr("$devdir/$a{name}", '');
}
sub find { no strict 'refs'; return &{"${P}::_find_nvme_device"}(@_) }

my $NQN_A = 'nqn.2016-01.com.lightbitslabs:uuid:aaaaaaaa-0000-4000-8000-00000000000a';
my $NQN_B = 'nqn.2016-01.com.lightbitslabs:uuid:bbbbbbbb-0000-4000-8000-00000000000b';
my $VOL_A = '10f48724-90e2-493b-bd02-265d1dca25f6';
my $VOL_B = 'f85c7a0d-4337-4fd1-b7df-9a48b55b8111';
my $CID_A = '01a29e1e-0428-7f62-be63-e7a934a0f0eb';
my $CID_B = '01a29e26-b6b8-723d-b013-81d1a9ded7d9';

# ── namespace UUID check ───────────────────────────────────────────────────────
mk_ns(name => 'nvme0n1', nsid => 11, nqn => $NQN_A, uuid => $VOL_A);
is( find($NQN_A, 11, $VOL_A), "$devdir/nvme0n1", 'matching UUID: device returned' );
is( find($NQN_A, 11, uc $VOL_A), "$devdir/nvme0n1", 'UUID comparison ignores case' );
{
    no warnings 'once';
    local $PVE::Storage::Custom::LightbitsPlugin::UUID_MISMATCH;
    is( find($NQN_A, 11, $VOL_B), undef, 'same NQN and NSID, another volume\'s UUID: not matched' );
    is_deeply( $PVE::Storage::Custom::LightbitsPlugin::UUID_MISMATCH, ['nvme0n1', $VOL_A],
        '  ...and the refused namespace is recorded for the error message' );
}
is( find($NQN_A, 11), "$devdir/nvme0n1", 'no UUID given: (NQN, NSID) match as before' );
mk_ns(name => 'nvme1n1', nsid => 12, nqn => $NQN_A);
is( find($NQN_A, 12, $VOL_B), "$devdir/nvme1n1", 'kernel without the uuid attribute: (NQN, NSID) match' );
mk_ns(name => 'nvme2n1', nsid => 13, nqn => $NQN_A, uuid => '00000000-0000-0000-0000-000000000000');
is( find($NQN_A, 13, $VOL_B), "$devdir/nvme2n1", 'all-zero UUID is not treated as a mismatch' );

# ── per-volume target ──────────────────────────────────────────────────────────
my @calls;
my %reply;
no warnings 'redefine';
*PVE::Storage::Custom::LightbitsPlugin::_api = sub {
    my ($scfg, $m, $path) = @_;
    push @calls, "$m $path";
    for my $re (keys %reply) {
        next unless $path =~ $re;
        my $r = $reply{$re};
        die $r->{die} if ref $r eq 'HASH' && $r->{die};
        return $r;
    }
    return {};
};
use warnings 'redefine';
my $clusters = { clusters => [
    { id => $CID_A, subsystemNqn => $NQN_A, discoveryEndpoints => ['10.0.0.20:8009', '10.0.0.21:8009'],
      clusterConnectionStatus => { accessConnectionStatus => 'Connected' } },
    { id => $CID_B, subsystemNqn => $NQN_B, discoveryEndpoints => ['10.0.0.23:8010'],
      clusterConnectionStatus => { accessConnectionStatus => 'Disconnected' } },
] };
%reply = ( qr{/api/v2/clusters$} => $clusters, qr{/api/v2/cluster$} => { subsystemNQN => 'nqn.entry' } );
sub target { no strict 'refs'; return &{"${P}::_vol_target"}(@_) }

my $scfg = { lb_api_host => 'icm:443', lb_nvme_host => '192.0.2.1:4420,192.0.2.2', lb_subsys_nqn => 'nqn.fixed' };
my ($nqn, $eps, $cid) = target($scfg, { clusterId => $CID_B });
is( $nqn, $NQN_B, 'ICM volume: NQN of the cluster that holds it, not lb_subsys_nqn' );
is_deeply( $eps, [ ['10.0.0.23', '8010'] ], '  ...discovery endpoint and port as ICM reports them' );
is( $cid, $CID_B, '  ...and the cluster id is returned' );
($nqn, $eps, $cid) = target($scfg, { clusterId => $CID_A });
is_deeply( [$nqn, scalar @$eps], [$NQN_A, 2], 'ICM volume on the other cluster resolves to that cluster' );
like( (eval { target($scfg, { clusterId => 'deadbeef-0000-4000-8000-000000000000' }); 1 } ? '' : $@),
    qr/is not attached to ICM/, 'a cluster ICM does not know is an error, not a fallback' );

@calls = ();
($nqn, $eps, $cid) = target($scfg, { nsid => 3 });
is( $nqn, 'nqn.fixed', 'volume without clusterId (a cluster\'s own API): storage entry NQN' );
is_deeply( $eps, [ ['192.0.2.1', 8009], ['192.0.2.2', 8009] ], '  ...lb_nvme_host hosts on the discovery port' );
is( $cid, undef, '  ...no cluster id' );
is( scalar(@calls), 0, '  ...and no extra API call' );
($nqn) = target({ lb_api_host => 'c:443', lb_nvme_host => '192.0.2.1' }, { clusterId => '' });
is( $nqn, 'nqn.entry', 'empty clusterId counts as none (NQN read from the cluster)' );

# ── discovery-client seed with several clusters ────────────────────────────────
{
    no strict 'refs';
    my $write = \&{"${P}::_write_dsc_conf"};
    my $read  = \&{"${P}::_read_dsc_conf"};
    my $drop  = \&{"${P}::_dsc_conf_drop_nqn"};
    $write->('s1', $scfg, 'nqn.host', $NQN_A, [ ['10.0.0.20', '8009'] ]);
    $write->('s1', $scfg, 'nqn.host', $NQN_B, [ ['10.0.0.23', '8010'] ]);
    is_deeply( [ $read->('s1') ],
        [ "-t tcp -a 10.0.0.20 -s 8009 -q nqn.host -n $NQN_A", "-t tcp -a 10.0.0.23 -s 8010 -q nqn.host -n $NQN_B" ],
        'a second cluster is added to the seed, the first kept' );
    $write->('s1', $scfg, 'nqn.host', $NQN_A, [ ['10.0.0.20', '8009'], ['10.0.0.21', '8009'] ]);
    is( scalar(grep { /-n \Q$NQN_A\E$/ } $read->('s1')), 2, 'rewriting a cluster replaces its lines (no duplicates)' );
    is( scalar(grep { /-n \Q$NQN_B\E$/ } $read->('s1')), 1, '  ...and leaves the other cluster alone' );
    $drop->('s1', $NQN_A);
    is_deeply( [ $read->('s1') ], [ "-t tcp -a 10.0.0.23 -s 8010 -q nqn.host -n $NQN_B" ], 'dropping one cluster keeps the other' );
    $drop->('s1', $NQN_B);
    ok( !-e "$dsc/discovery.d/lightbits-s1.conf", 'dropping the last cluster removes the file' );
    $write->('s2', $scfg, 'nqn.host', 'nqn.fixed');
    is_deeply( [ $read->('s2') ],
        [ '-t tcp -a 192.0.2.1 -s 8009 -q nqn.host -n nqn.fixed', '-t tcp -a 192.0.2.2 -s 8009 -q nqn.host -n nqn.fixed' ],
        'without ICM endpoints the seed is built from lb_nvme_host as before' );
}

# ── status ─────────────────────────────────────────────────────────────────────
{
    no warnings 'once', 'redefine';
    %PVE::Storage::Custom::LightbitsPlugin::ICM_PROBE = ();
    local *PVE::Storage::Custom::LightbitsPlugin::_with_jwt = sub { $_[0] };
    %reply = ( qr{/api/v2/clusters$} => $clusters,
               qr{/api/v2/cluster$}  => { die => "501 Not Implemented\n" },
               qr{/api/v2/version$}  => { serviceType => 'ICM' } );
    @calls = ();
    is_deeply( [ $class->status('s1', { lb_api_host => 'icm:443' }, {}) ], [0, 0, 0, 1],
        'status through ICM: active, no capacity' );
    @calls = ();
    $class->status('s1', { lb_api_host => 'icm:443' }, {});
    is_deeply( \@calls, ['GET /api/v2/clusters'], 'once known to be ICM, status is a single call' );
    $_->{clusterConnectionStatus}{accessConnectionStatus} = 'Disconnected' for @{ $clusters->{clusters} };
    is_deeply( [ $class->status('s1', { lb_api_host => 'icm:443' }, {}) ], [0, 0, 0, 0],
        'no connected cluster behind ICM: inactive' );
    %reply = ( qr{/api/v2/cluster$} => { die => "500 Can't connect\n" }, qr{/api/v2/version$} => { die => "500 Can't connect\n" } );
    my @w; local $SIG{__WARN__} = sub { push @w, @_ };
    is_deeply( [ $class->status('s3', { lb_api_host => 'down:443' }, {}) ], [0, 0, 0, 0], 'unreachable endpoint: inactive' );
    like( "@w", qr/is unreachable: 500 Can't connect/, '  ...with the original error reported' );
    %reply = ( qr{/api/v2/cluster$} => { statistics => { estimatedLogicalStorage => 100, estimatedFreeLogicalStorage => 60 } } );
    @calls = ();
    is_deeply( [ $class->status('s4', { lb_api_host => 'cluster:443' }, {}) ], [100, 60, 40, 1], 'a cluster: capacity as before' );
    is_deeply( \@calls, ['GET /api/v2/cluster'], '  ...with the one call as before' );
}

# ── rollback refused through ICM ───────────────────────────────────────────────
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::LightbitsPlugin::_with_jwt = sub { $_[0] };
    %reply = ( qr{/snapshots$}  => { snapshots => [ { name => "snap-$VOL_A-s1", UUID => 'aaaaaaaa-0000-4000-8000-000000000001', sourceVolumeUUID => $VOL_A } ] },
               qr{/snapshots/}  => { size => 1 },
               qr{/volumes/}    => { size => 1, clusterId => $CID_A } );
    my $err = eval { $class->volume_rollback_is_possible({}, 's1', "vm-100-$VOL_A", 's1'); 1 } ? '' : $@;
    like( $err, qr/not available when lb_api_host is Lightbits ICM/, 'rollback is refused up front for an ICM volume' );
    %reply = ( qr{/snapshots$}  => { snapshots => [ { name => "snap-$VOL_A-s1", UUID => 'aaaaaaaa-0000-4000-8000-000000000001', sourceVolumeUUID => $VOL_A } ] },
               qr{/snapshots/}  => { size => 1 },
               qr{/volumes/}    => { size => 1 } );
    is( eval { $class->volume_rollback_is_possible({}, 's1', "vm-100-$VOL_A", 's1') }, 1, 'and still allowed for a cluster volume' );
}

# ── token expiry ───────────────────────────────────────────────────────────────
{
    no strict 'refs'; no warnings 'once';
    local $PVE::Storage::Custom::LightbitsPlugin::PROBE_CLOCK = sub { 1_000_000 };
    my $jwt = sub { join '.', encode_base64url('{"alg":"RS256"}'), encode_base64url(encode_json({ exp => $_[0] })), 'sig' };
    my $days = \&{"${P}::_token_days_left"};
    is( $days->($jwt->(1_000_000 + 10 * 86400 + 5)), 10, 'days left read from the token' );
    is( $days->($jwt->(1_000_000 - 86400 * 2)), -2, 'expired token: negative' );
    is( $days->($jwt->(1_000_000 - 1)), -1, 'expired a second ago: negative, not 0' );
    is( $days->($jwt->(1_000_000 - 86399)), -1, 'expired just under a day ago: negative, not 0' );
    is( $days->($jwt->(1_000_000 + 3600)), 0, 'an hour left: 0 days, not yet expired' );
    is( $days->('not-a-jwt'), undef, 'not a JWT: unknown' );
    is( $days->(join '.', 'a', encode_base64url('{"sub":"x"}'), 'c'), undef, 'no exp claim: unknown' );
}

# ── a volume being deleted is not listed ───────────────────────────────────────
{
    no warnings 'redefine';
    local *PVE::Storage::Custom::LightbitsPlugin::_with_jwt = sub { $_[0] };
    my @lbl = ( { key => 'pveVmid', value => '100' }, { key => 'pveNode', value => 'node-a' } );
    %reply = ( qr{/api/v2/volumes\?} => { volumes => [
        { UUID => $VOL_A, name => 'vm-100-a', size => 1, state => 'Available', labels => [@lbl], clusterId => $CID_A },
        { UUID => $VOL_B, name => 'vm-100-b', size => 1, state => 'Deleting',  labels => [@lbl], clusterId => $CID_B },
    ] } );
    my $res = $class->list_images('s1', { lb_owner_id => 'node-a' }, undef, undef, {});
    is_deeply( [ map { $_->{volid} } @$res ], [ "s1:vm-100-$VOL_A" ],
        'list_images leaves out a volume in state Deleting (ICM shows it until its next refresh)' );
}

done_testing();
