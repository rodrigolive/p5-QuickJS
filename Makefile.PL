use strict;
use warnings;
use ExtUtils::MakeMaker;

WriteMakefile(
    NAME             => 'QuickJS',
    VERSION_FROM     => 'lib/QuickJS.pm',
    AUTHOR           => 'Rodrigo Gonzalez (RODRIGO)',
    LICENSE          => 'perl_5',
    ABSTRACT         => 'Perl interface to QuickJS JavaScript engine (Duktape-compatible API)',
    MIN_PERL_VERSION => '5.010',
    PREREQ_PM        => {
        'JavaScript::QuickJS' => '0.18',
        'Exporter'            => 0,
        'Carp'                => 0,
        'Scalar::Util'        => 0,
        'Data::Dumper'        => 0,
    },
    TEST_REQUIRES    => {
        'Test::More'  => '0.96',
        'Test::Fatal' => '0.014',
        'Try::Tiny'   => '0.24',
        'FindBin'     => 0,
    },
    CONFIGURE_REQUIRES => {
        'ExtUtils::MakeMaker' => '6.64',
    },
    META_MERGE       => {
        'meta-spec' => { version => 2 },
        resources   => {
            repository => {
                type => 'git',
                url  => 'https://github.com/rodrigolive/QuickJS.git',
                web  => 'https://github.com/rodrigolive/QuickJS',
            },
            bugtracker => {
                web => 'https://github.com/rodrigolive/QuickJS/issues',
            },
        },
    },
);
