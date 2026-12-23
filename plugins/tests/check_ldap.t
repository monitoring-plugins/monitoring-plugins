#! /usr/bin/perl -w -I ..
#
# Test check_ldap against a small LDAP server, which accepts every bind and
# answers every search with one entry
#

use strict;
use Test::More;
use NPTest;
use FindBin qw($Bin);
use Socket qw(MSG_PEEK);

eval { require IO::Socket::IP; };
plan skip_all => "Missing required module for test: $@" if $@;
plan skip_all => "No check_ldap compiled" unless -x "./check_ldap";
plan skip_all => "No support for -4 and -6 in the LDAP library"
	if `./check_ldap -H 127.0.0.1 -p 1 -b dc=example -4` =~ /not supported/;

my $has_ssl = eval { require IO::Socket::SSL; };

# the certificate for the tests is self-signed
$ENV{'LDAPTLS_REQCERT'} = "never";

my @pids;

my $port_ipv4 = start_server("127.0.0.1");
my $port_ipv6 = start_server("::1");
plan skip_all => "Can not listen on 127.0.0.1" unless $port_ipv4;
plan tests => 20;

my $connected   = '/^\[OK\]/';
my $unreachable = '/could not connect to the server at port \d+/';

# a server which is only reachable with IPv4
check("-H 127.0.0.1 -p $port_ipv4",    0, $connected);
check("-H 127.0.0.1 -p $port_ipv4 -4", 0, $connected);
check("-H localhost -p $port_ipv4 -4", 0, $connected);
check("-H 127.0.0.1 -p $port_ipv4 -6", 2, $unreachable);
check("-H localhost -p $port_ipv4 -6", 2, $unreachable);

SKIP: {
	skip "IO::Socket::SSL not available", 4 unless $has_ssl;
	check("-H 127.0.0.1 -p $port_ipv4 -4 --ssl",         0, $connected);
	check("-H 127.0.0.1 -p $port_ipv4 -4 -3 --starttls", 0, $connected);
}

# a server which is only reachable with IPv6
SKIP: {
	skip "Can not listen on ::1", 6 unless $port_ipv6;
	check("-H ::1 -p $port_ipv6 -6",   0, $connected);
	check("-H [::1] -p $port_ipv6 -6", 0, $connected);
	check("-H ::1 -p $port_ipv6 -4",   2, $unreachable);
}

sub check {
	my ($arguments, $return_code, $output) = @_;
	my $command = "./check_ldap $arguments -b dc=example -t 5";
	my $result  = NPTest->testCmd($command);
	is($result->return_code, $return_code, $command);
	like($result->output, $output, "output ok");
}

# returns the port or nothing, if it is not possible to listen on that address
sub start_server {
	my $socket = IO::Socket::IP->new(
		LocalHost        => $_[0],
		LocalPort        => 0,
		Listen           => 5,
		GetAddrInfoFlags => 0, # the default ignores ::1, if there is no other IPv6 address
	) or return;

	my $pid = fork;
	defined $pid or die "Failed to fork";
	if (!$pid) {
		undef @pids;
		local $SIG{'PIPE'} = 'IGNORE';
		while (my $client = $socket->accept) {
			serve($client);
		}
		exit;
	}
	push @pids, $pid;

	return $socket->sockport;
}

sub serve {
	my ($client) = @_;

	# a TLS handshake instead of a LDAP message
	recv($client, my $first_byte, 1, MSG_PEEK);
	start_tls($client) if $first_byte eq "\x16";

	while (my ($id, $operation) = read_message($client)) {
		if ($operation == 0x60) {
			# bind
			print $client ldap_result($id, "\x61");
		} elsif ($operation == 0x63) {
			# search, the entry has the name "dc=example" and no attributes
			print $client ldap_message($id, "\x64\x0e\x04\x0adc=example\x30\x00");
			print $client ldap_result($id, "\x65");
		} elsif ($operation == 0x77) {
			# extended request, STARTTLS is the only one used by check_ldap
			print $client ldap_result($id, "\x78");
			start_tls($client);
		} else {
			last;
		}
	}
	close $client;
}

sub start_tls {
	IO::Socket::SSL->start_SSL(
		$_[0],
		SSL_server    => 1,
		SSL_cert_file => "$Bin/certs/server-cert.pem",
		SSL_key_file  => "$Bin/certs/server-key.pem",
	);
}

# returns the message id and the type of the operation
sub read_message {
	my ($client) = @_;

	read($client, my $header, 2) or return;
	my $length = ord(substr($header, 1));
	if ($length & 0x80) {
		read($client, my $long_length, $length & 0x7f) or return;
		$length = hex(unpack("H*", $long_length));
	}
	read($client, my $message, $length) or return;

	my $id_length = ord(substr($message, 1));
	return (substr($message, 2, $id_length), ord(substr($message, 2 + $id_length)));
}

sub ldap_message {
	my ($id, $operation) = @_;
	my $message = "\x02" . chr(length $id) . $id . $operation;
	return "\x30" . chr(length $message) . $message;
}

# resultCode success, no matchedDN and no diagnosticMessage
sub ldap_result {
	my ($id, $type) = @_;
	return ldap_message($id, "$type\x07\x0a\x01\x00\x04\x00\x04\x00");
}

END {
	local $?;
	foreach my $pid (@pids) {
		kill "TERM", $pid;
		waitpid $pid, 0;
	}
}
