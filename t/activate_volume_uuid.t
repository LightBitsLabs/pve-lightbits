#!/usr/bin/perl
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026-present Lightbits Labs Ltd.
#
# activate_volume must never hand out a device that belongs to another
# volume. Two clusters reuse namespace IDs, so a volume that lives on another
# cluster than the one this host is connected to finds "its" NSID occupied by
# an unrelated volume (live, 2026-12-23: the guest started on that volume's
# disk). The device UUID is compared with the volume UUID:
#
#  - another volume's UUID on the matching (NQN, NSID): refused, naming both
#    volumes, after a short grace period instead of the full device wait;
#  - no symlink is left behind;
#  - the volume's own UUID: activated as before.

use strict;
use warnings;
use Test::More;
use FindBin;
use File::Temp qw(tempdir);
use File::Path qw(make_path);

my $sleeps = 0;
BEGIN { no warnings 'once'; *CORE::GLOBAL::sleep = sub { $sleeps++; 1 }; }

use lib "$FindBin::RealBin/stubs";
require "$FindBin::RealBin/../LightbitsPlugin.pm";

my $class  = 'PVE::Storage::Custom::LightbitsPlugin';
my $links  = tempdir(CLEANUP => 1);
my $sysblk = tempdir(CLEANUP => 1);
my $devdir = tempdir(CLEANUP => 1);
my $NQN    = 'nqn.2016-01.com.lightbitslabs:uuid:aaaaaaaa-0000-4000-8000-00000000000a';
my $MINE   = 'f85c7a0d-4337-4fd1-b7df-9a48b55b8111';
my $OTHER  = '10f48724-90e2-493b-bd02-265d1dca25f6';
my $scfg   = { lb_project => 'default', lb_owner_id => 'node-a', lb_nvme_host => '192.0.2.1:4420' };
my $vol    = { nsid => 11, acl => { values => ['nqn.host.local'] },
               labels => [ { key => 'pveVmid', value => '100' }, { key => 'pveNode', value => 'node-a' } ] };

no warnings 'redefine', 'once';
$PVE::Storage::Custom::LightbitsPlugin::SYMLINK_DIR = $links;
$PVE::Storage::Custom::LightbitsPlugin::SYS_BLOCK   = $sysblk;
$PVE::Storage::Custom::LightbitsPlugin::DEV_DIR     = $devdir;
*PVE::Storage::Custom::LightbitsPlugin::_api            = sub { my (undef,$m)=@_; return $vol if $m eq 'GET'; return {} };
*PVE::Storage::Custom::LightbitsPlugin::_host_nqn       = sub { 'nqn.host.local' };
*PVE::Storage::Custom::LightbitsPlugin::_subsys_nqn     = sub { $NQN };
*PVE::Storage::Custom::LightbitsPlugin::_write_dsc_conf = sub { 1 };
*PVE::Storage::Custom::LightbitsPlugin::_is_connected   = sub { 1 };
*PVE::Storage::Custom::LightbitsPlugin::_is_block       = sub { -e $_[0] };
use warnings 'redefine', 'once';

sub wr { my ($f, $c) = @_; make_path($f =~ m{(.*)/[^/]+$}); open(my $fh, '>', $f) or die $!; print $fh $c; close $fh }
sub ns { my ($uuid) = @_;
    wr("$sysblk/nvme0n1/nsid", "11\n"); wr("$sysblk/nvme0n1/device/subsysnqn", "$NQN\n");
    wr("$sysblk/nvme0n1/uuid", "$uuid\n"); wr("$devdir/nvme0n1", '');
}
sub activate { $sleeps = 0; my $ok = eval { $class->activate_volume('lb', $scfg, "vm-100-$MINE", undef, {}) }; return ($ok, $@) }

ns($OTHER);
my ($ok, $err) = activate();
ok( !$ok, 'activation fails when the (NQN, NSID) device carries another volume\'s UUID' );
like( $err, qr/^Refusing to attach volume \Q$MINE\E/, '  ...as an explicit refusal' );
like( $err, qr{/dev/nvme0n1, which belongs to another volume \(\Q$OTHER\E\)}, '  ...naming the device and the volume it belongs to' );
ok( !-l "$links/lb/$MINE", '  ...and no symlink is created' );
cmp_ok( $sleeps, '<', 10, '  ...after a short grace period, not the full device wait' );

ns($MINE);
($ok, $err) = activate();
is( $err, '', 'activation succeeds when the device carries the volume\'s own UUID' );
is( readlink("$links/lb/$MINE"), "$devdir/nvme0n1", '  ...and links it' );

# Mismatches count only while consecutive: four mismatching probes, one probe
# that sees no namespace, one more mismatch, then the right device. The count
# starts again after the empty probe, so the device is found on probe seven.
unlink "$links/lb/$MINE";
{
    my @seq = ($OTHER, $OTHER, $OTHER, $OTHER, undef, $OTHER, $MINE);
    my $real = \&PVE::Storage::Custom::LightbitsPlugin::_find_nvme_device;
    no warnings 'redefine';
    local *PVE::Storage::Custom::LightbitsPlugin::_find_nvme_device = sub {
        my $u = shift @seq;
        if (defined $u) { ns($u) } else { unlink "$sysblk/nvme0n1/nsid" }
        return $real->(@_);
    };
    ($ok, $err) = activate();
    is( $err, '', 'a probe without a namespace restarts the mismatch count' );
    is( scalar @seq, 0, '  ...and the device is found on the seventh probe' );
}

done_testing();
