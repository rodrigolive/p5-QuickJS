use strict;
use warnings;
use ExtUtils::MakeMaker;
use File::Spec;

my $libpath = File::Spec->catfile('quickjs', 'libquickjs.a');
my @libs = ($^O eq 'MSWin32') ? () : qw(-lm -ldl);

WriteMakefile(
    NAME             => 'QuickJS',
    VERSION_FROM     => 'lib/QuickJS.pm',
    AUTHOR           => 'Rodrigo Gonzalez (RODRIGO)',
    LICENSE          => 'perl_5',
    ABSTRACT         => 'Perl interface to QuickJS JavaScript engine (Duktape-compatible API)',
    MIN_PERL_VERSION => '5.010',
    PREREQ_PM        => {
        'Exporter'            => 0,
        'Carp'                => 0,
        'Scalar::Util'        => 0,
        'Data::Dumper'        => 0,
    },
    INC              => '-I. -Iquickjs -Ieasyxs',
    LIBS             => "@libs",
    OBJECT           => join(' ', '$(BASEEXT)$(OBJ_EXT)', $libpath),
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

package MY;
sub postamble {
    my $libpath = File::Spec->catfile('quickjs', 'libquickjs.a');
    return <<"MAKE_FRAG";

$libpath:
\t+\$(MAKE) -C quickjs libquickjs.a

MAKE_FRAG
}
