#!/usr/bin/perl
# 由 Apple 平台签名的 perl 加载 MediaRemote 适配器 dylib。
# macOS 15.4+ 起 app 内进程读不到 NowPlaying，平台二进制 perl 可以。
use strict;
use warnings;
use DynaLoader;

$| = 1;
my ($library, $mode) = @ARGV;
$mode //= "watch";
my %entries = map { $_ => "edgedock_np_$_" } qw(get watch);
die "now-playing: unknown mode\n" unless exists $entries{$mode};
die "usage: now-playing.pl <library> [get|watch]\n" unless defined $library && -f $library;
my $handle = DynaLoader::dl_load_file($library, 0)
    or die "now-playing: cannot load: " . DynaLoader::dl_error() . "\n";
my $symbol = DynaLoader::dl_find_symbol($handle, $entries{$mode})
    or die "now-playing: entry missing: " . DynaLoader::dl_error() . "\n";
DynaLoader::dl_install_xsub("main::edgedock_run", $symbol);
edgedock_run();
