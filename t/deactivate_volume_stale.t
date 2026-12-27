#!/usr/bin/perl
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026-present Lightbits Labs Ltd.
#
# deactivate_volume must not act on what a stale or dangling device link
# suggests:
#   - a link whose device now carries another volume (device name reused by
#     an unrelated subsystem) must not select that subsystem for disconnect;
#   - a remaining link whose device is gone (connection loss) still counts as
#     a user of the cluster, so its discovery-client seed entry is kept;
#   - an endpoint known to be ICM never falls back to lb_subsys_nqn.

use strict;
use warnings;
use Test::More;
use FindBin;
use File::Temp qw(tempdir);
use File::Path qw(make_path);

use lib "$FindBin::RealBin/stubs";
require "$FindBin::RealBin/../LightbitsPlugin.pm";

my $class = 'PVE::Storage::Custom::LightbitsPlugin';
my $NQN_A = 'nqn.2016-01.com.lightbitslabs:uuid:cluster-a';
my $NQN_B = 'nqn.2016-01.com.example:other-consumer';

my $symlink_root = tempdir(CLEANUP => 1);
my $sysfs_root   = tempdir(CLEANUP => 1);

no warnings 'once';
local $PVE::Storage::Custom::LightbitsPlugin::SYMLINK_DIR = $symlink_root;
local $PVE::Storage::Custom::LightbitsPlugin::SYS_BLOCK   = $sysfs_root;
use warnings 'once';

sub put { my ($f, $v) = @_; open(my $fh, '>', $f) or die $!; print $fh "$v\n"; close $fh }

my (@removed_conf, @dropped, @disconnected);
no warnings 'redefine', 'once';
local *PVE::Storage::Custom::LightbitsPlugin::_remove_dsc_conf   = sub { push @removed_conf, $_[0] };
local *PVE::Storage::Custom::LightbitsPlugin::_dsc_conf_drop_nqn = sub { push @dropped, $_[1] };
local *PVE::Storage::Custom::LightbitsPlugin::_is_connected      = sub { 1 };
local *PVE::Storage::Custom::LightbitsPlugin::run_command        = sub { push @disconnected, $_[0][-1] };
local *PVE::Storage::Custom::LightbitsPlugin::_api               = sub { die "unexpected API call $_[2]\n" };
use warnings 'redefine', 'once';

my $uuid1 = 'feedface-0000-4000-8000-000000000001';
my $uuid2 = 'feedface-0000-4000-8000-000000000002';
my $other = 'deadbeef-0000-4000-8000-00000000000f';
my $scfg  = { lb_api_host => 'a.example:443', lb_subsys_nqn => $NQN_A };

# ── stale link: nvme0n1 now is another subsystem's namespace ──────────────────
make_path("$sysfs_root/nvme0n1/device");
put("$sysfs_root/nvme0n1/device/subsysnqn", $NQN_B);
put("$sysfs_root/nvme0n1/uuid", $other);
make_path("$symlink_root/lb");
symlink('/dev/nvme0n1', "$symlink_root/lb/$uuid1") or die $!;

$class->deactivate_volume('lb', $scfg, "vm-100-$uuid1", undef, {});
ok( !-l "$symlink_root/lb/$uuid1", 'the stale link is removed' );
is_deeply( \@disconnected, [$NQN_A],
    'the disconnect targets the storage entry\'s cluster, not the subsystem behind the reused device' );

# ── same device, matching UUID: the link is trusted ───────────────────────────
@disconnected = ();
put("$sysfs_root/nvme0n1/uuid", $uuid1);
symlink('/dev/nvme0n1', "$symlink_root/lb/$uuid1") or die $!;
$class->deactivate_volume('lb', $scfg, "vm-100-$uuid1", undef, {});
is_deeply( \@disconnected, [$NQN_B], 'a link whose device still is the volume names the subsystem' );

# ── a remaining dangling link keeps the seed entry ────────────────────────────
@disconnected = (); @dropped = (); @removed_conf = ();
put("$sysfs_root/nvme0n1/device/subsysnqn", $NQN_A);
symlink('/dev/nvme0n1', "$symlink_root/lb/$uuid1") or die $!;
symlink('/dev/nvme7n9', "$symlink_root/lb/$uuid2") or die $!;   # no sysfs entry
$class->deactivate_volume('lb', $scfg, "vm-100-$uuid1", undef, {});
is_deeply( \@dropped, [], 'the seed entry is kept while a remaining link cannot be resolved' );
is_deeply( \@removed_conf, [], 'the seed file is kept as well' );
unlink "$symlink_root/lb/$uuid2";

# ── known ICM endpoint, no link, lb_subsys_nqn set: no fallback to it ─────────
@disconnected = (); @removed_conf = ();
{
    no warnings 'once';
    local %PVE::Storage::Custom::LightbitsPlugin::ICM_PROBE =
        ('a.example:443' => [1, $PVE::Storage::Custom::LightbitsPlugin::PROBE_CLOCK->()]);
    $class->deactivate_volume('lb', $scfg, "vm-100-$uuid1", undef, {});
}
is_deeply( \@disconnected, [], 'nothing is disconnected for an ICM volume without a link' );
is_deeply( \@removed_conf, ['lb'], 'the seed of the idle ICM storage is removed' );

done_testing();
