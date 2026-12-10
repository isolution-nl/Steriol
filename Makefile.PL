use v5.36;
use ExtUtils::MakeMaker;

WriteMakefile(
    NAME             => 'Steriol',
    AUTHOR           => 'Ruud H.G. van Tol <druid62@isolution.nl>',
    VERSION_FROM     => 'lib/Steriol.pm',
    ABSTRACT_FROM    => 'lib/Steriol.pm',
    LICENSE          => 'mit',
    MIN_PERL_VERSION => '5.036',
    EXE_FILES        => ['script/steriol_dump'],
    CONFIGURE_REQUIRES => {
        'ExtUtils::MakeMaker' => '6.64',
    },
    PREREQ_PM => {
        'B'              => 0,
        'Carp'           => 0,
        'Exporter'       => 0,
        'Getopt::Long'   => 0,
        'Math::BigFloat' => 0,
        'Math::BigInt'   => 0,
        'Math::BigRat'   => 0,
        'POSIX'          => 0,
        'Pod::Usage'     => 0,
        'Scalar::Util'   => 0,
    },
    TEST_REQUIRES => {
        'File::Spec' => 0,
        'FindBin'    => 0,
        'Test::More' => '0.96',
    },
    META_MERGE => {
        'meta-spec' => { version => 2 },
        resources   => {
            repository => {
                type => 'git',
                url  => 'https://github.com/isolution-nl/Steriol.git',
                web  => 'https://github.com/isolution-nl/Steriol',
            },
            bugtracker => { web => 'https://github.com/isolution-nl/Steriol/issues' },
            homepage   => 'https://rud1-lang.org',
        },
        prereqs => {
            develop => {
                requires => { 'Test::Pod' => '1.41' },
                recommends => { 'Test::Pod::Coverage' => '1.08', 'Pod::Coverage::TrustPod' => 0 },
            },
        },
        no_index => { directory => [qw(t xt maint)] },
    },
    dist  => { COMPRESS => 'gzip -9f', SUFFIX => 'gz' },
);
