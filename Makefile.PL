use v5.36;
use Config;
use ExtUtils::MakeMaker;

# The XS backend is built when a C compiler works, unless STERIOL_PP is
# set; without it the pure-Perl backend does everything.
my $xs = !$ENV{STERIOL_PP} && eval {
    require ExtUtils::CBuilder;
    ExtUtils::CBuilder->new(quiet => 1)->have_compiler;
};
my %xs;
if ($xs) {
    my $threads = $Config{i_pthread} || $Config{usethreads} || $^O eq 'darwin' || $^O eq 'linux'
        || $^O =~ /bsd/i;
    $threads = 0 if $ENV{STERIOL_NO_THREADS} || $^O eq 'MSWin32';
    %xs = (
        XSMULTI => 1,
        DEFINE  => $threads ? '' : '-DSTERIOL_NO_THREADS',
        LIBS    => [ $threads && $^O ne 'darwin' ? '-lpthread' : '' ],
        OPTIMIZE => $ENV{STERIOL_OPTIMIZE} // '-O2',
        INC      => '-Isrc',
        depend   => { 'lib/Steriol/XS$(OBJ_EXT)' => 'src/steriol_core.h' },
    );
    print "Building the XS backend", ($threads ? ' with worker threads' : ''), ".\n";
}
else {
    # no compiler: leave XS.xs and Steriol::XS out of the build
    require File::Find;
    my @pm;
    File::Find::find({ no_chdir => 1, wanted => sub { push @pm, $_ if /\.(?:pm|pod)\z/ } }, 'lib');
    %xs = (
        XS => {},
        C  => [],
        H  => [],
        PM => { map { ($_ => '$(INST_LIB)/' . s{\Alib/}{}r) } grep { !m{/XS\.pm\z} } @pm },
    );
    print "No C compiler: the pure-Perl backend only.\n";
}

WriteMakefile(
    %xs,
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
