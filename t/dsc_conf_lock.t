#!/usr/bin/perl
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026-present Lightbits Labs Ltd.
#
# The discovery-client seed of a storage entry behind ICM is changed per
# cluster (read, change, replace). Several tasks do that at the same time
# when VMs with disks on different clusters start together, and none of them
# may lose another's cluster.

use strict;
use warnings;
use Test::More;
use FindBin;
use File::Temp qw(tempdir);

use lib "$FindBin::RealBin/stubs";
require "$FindBin::RealBin/../LightbitsPlugin.pm";

my $P   = 'PVE::Storage::Custom::LightbitsPlugin';
my $dsc = tempdir(CLEANUP => 1);
no warnings 'once';
$PVE::Storage::Custom::LightbitsPlugin::DSC_ROOT_DIR = $dsc;
$PVE::Storage::Custom::LightbitsPlugin::DSC_CONF_DIR = "$dsc/discovery.d";
use warnings 'once';

my $N = 12;
my @pids;
for my $i (1..$N) {
    my $pid = fork() // die "fork: $!";
    if (!$pid) {
        my $nqn = "nqn.2016-01.com.lightbitslabs:uuid:cluster-$i";
        for my $round (1..15) {
            PVE::Storage::Custom::LightbitsPlugin::_write_dsc_conf('lb', {}, 'nqn.host', $nqn, [["192.0.2.$i", 8009]]);
            PVE::Storage::Custom::LightbitsPlugin::_dsc_conf_drop_nqn('lb', $nqn) if $round < 15;
        }
        exit 0;
    }
    push @pids, $pid;
}
my $failed = 0;
for (@pids) { waitpid($_, 0); $failed++ if $? }
is( $failed, 0, 'all writers finished' );

my @lines = PVE::Storage::Custom::LightbitsPlugin::_read_dsc_conf('lb');
my %seen = map { /-n (\S+)/ ? ($1 => 1) : () } @lines;
is( scalar keys %seen, $N, "the seed lists all $N clusters after concurrent updates" );
is( scalar @lines, $N, '  ...one line each, none duplicated' );

done_testing();
