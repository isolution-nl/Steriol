use v5.36;
use Config;
use ExtUtils::MakeMaker;
use List::Util ();
use File::Spec ();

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
    my ($inc, $libs, @define) = ('', '');
    push @define, '-DSTERIOL_NO_THREADS' unless $threads;
    for my $z (compression_libraries()) {
        push @define, "-DSTERIOL_HAVE_\U$z->{name}";
        $inc  .= " $z->{cflags}" if length $z->{cflags} && index($inc, $z->{cflags}) < 0;
        $libs .= " $z->{libs}";
    }
    $libs .= ' -lpthread' if $threads && $^O ne 'darwin';
    %xs = (
        XSMULTI => 1,
        DEFINE  => join(' ', @define),
        LIBS    => [ $libs =~ s/\A\s+//r ],
        OPTIMIZE => $ENV{STERIOL_OPTIMIZE} // '-O2',
        INC      => "-Isrc$inc",
        depend   => { 'lib/Steriol/XS$(OBJ_EXT)' => 'src/steriol_core.h src/steriol_codec.h' },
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

# For PAUSE: every package, by its file, at the distribution's version
# (Steriol::Spec is POD only).
my $version = '0.003';
my %provides = map {
    my $file = 'lib/' . s{::}{/}gr . '.pm';
    ($_ => { file => $file, version => $version })
} qw(
    Steriol Steriol::Bytes Steriol::Compress Steriol::Decoder Steriol::Decoder::PP Steriol::Decoder::XS
    Steriol::Dump Steriol::Encoder Steriol::Encoder::PP Steriol::Encoder::XS Steriol::Exact
    Steriol::Hash::Ordered Steriol::Packed Steriol::Plugin Steriol::Reader Steriol::Registry
    Steriol::Sint Steriol::State Steriol::Typed Steriol::Writer Steriol::XS
);

# make dist: no extended attributes in the tarball (macOS adds one to every
# file, which GNU tar warns about on unpacking), where tar knows the flag.
my $tarflags = system('tar --no-xattrs -cf ' . File::Spec->devnull . ' Makefile.PL >'
    . File::Spec->devnull . ' 2>&1') == 0 ? '--no-xattrs -cvf' : 'cvf';

WriteMakefile(
    %xs,
    DIR              => [],    # no subdirectory builds (a local _*/ copy must not join in)
    NAME             => 'Steriol',
    AUTHOR           => 'Ruud H.G. van Tol <druud@cpan.org>',
    VERSION_FROM     => 'lib/Steriol.pm',
    # An odd version is a trial release: 0.003 goes to CPAN as a TRIAL
    # (META release_status 'testing', make dist writes
    # Steriol-0.003-TRIAL.tar.gz); an even one is stable.
    ($version =~ /[13579]\z/ ? (DISTVNAME => "Steriol-$version-TRIAL") : ()),
    ABSTRACT_FROM    => 'lib/Steriol.pm',
    LICENSE          => 'mit',
    MIN_PERL_VERSION => '5.036',
    EXE_FILES        => ['script/steriol_dump'],
    CONFIGURE_REQUIRES => {
        'Config'              => 0,
        'ExtUtils::CBuilder'  => 0,
        'ExtUtils::MakeMaker' => '6.64',
        'File::Find'          => 0,
        'File::Spec'          => 0,
        'File::Temp'          => 0,
        'List::Util'          => 0,
    },
    BUILD_REQUIRES => {
        'ExtUtils::ParseXS' => 0,
    },
    PREREQ_PM => {
        'B'              => 0,
        'Carp'           => 0,
        'Compress::Raw::Zlib' => 0,
        'Compress::Zlib' => 0,
        'constant'       => 0,
        'Exporter'       => 0,
        'feature'        => 0,
        'Getopt::Long'   => 0,
        'List::Util'     => 0,
        'Math::BigFloat' => 0,
        'Math::BigInt'   => 0,
        'Math::BigRat'   => 0,
        'overload'       => 0,
        'POSIX'          => 0,
        'Pod::Usage'     => 0,
        'Scalar::Util'   => 0,
        'strict'         => 0,
        'warnings'       => 0,
        'XSLoader'       => 0,
    },
    TEST_REQUIRES => {
        'Config'     => 0,
        'File::Spec' => 0,
        'Digest::SHA' => 0,
        'File::Temp' => 0,
        'FindBin'    => 0,
        'lib'        => 0,
        'Test::More' => '0.96',
    },
    META_MERGE => {
        'meta-spec' => { version => 2 },
        ($version =~ /[13579]\z/ ? (release_status => 'testing') : ()),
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
            runtime => {
                # the pure-Perl backend's Snappy and Zstandard
                recommends => { 'Compress::Snappy' => 0, 'Compress::Zstd' => 0 },
            },
            test => {
                recommends => { 'threads' => 0 },
            },
            develop => {
                requires => { 'Test::Pod' => '1.41' },
                recommends => { 'Test::Pod::Coverage' => '1.08', 'Pod::Coverage::TrustPod' => 0,
                    'Sereal::Encoder' => 0, 'Sereal::Decoder' => 0 },
            },
        },
        no_index => { directory => [qw(t xt maint src)] },
        provides => \%provides,
    },
    dist  => { COMPRESS => 'gzip -9f', SUFFIX => 'gz', TARFLAGS => $tarflags },
);

# Document compression in the XS backend: the system's libraries, each
# used when it is found (pkg-config first, then the usual prefixes,
# Homebrew's and MacPorts' included) and a test program with it compiles,
# links and runs. Nothing is bundled. Without a library its method is an
# error at run time that names it. STERIOL_NO_ZSTD, STERIOL_NO_ZLIB and
# STERIOL_NO_SNAPPY leave one out on purpose.
sub compression_libraries {
    my @lib = (
        { name => 'zstd', pc => 'libzstd', header => 'zstd.h', lib => 'zstd',
          code => 'return ZSTD_versionNumber() > 0 ? 0 : 1;' },
        { name => 'zlib', pc => 'zlib', header => 'zlib.h', lib => 'z',
          code => 'return zlibVersion()[0] ? 0 : 1;' },
        { name => 'snappy', pc => 'snappy', header => 'snappy-c.h', lib => 'snappy',
          code => 'return snappy_max_compressed_length(1) > 0 ? 0 : 1;' },
    );
    my @prefix = grep { -d } qw(/opt/homebrew /usr/local /opt/local /usr/pkg /usr);
    my @found;
    for my $l (@lib) {
        if ($ENV{"STERIOL_NO_\U$l->{name}"}) {
            print "  $l->{name}: left out (STERIOL_NO_\U$l->{name}\E)\n";
            next;
        }
        my @try;
        if (my $pc = pkg_config($l->{pc})) { push @try, $pc }
        push @try, [ '', "-l$l->{lib}" ];
        push @try, map { [ "-I$_/include", "-L$_/lib -l$l->{lib}" ] } grep { -e "$_/include/$l->{header}" } @prefix;
        my $ok = List::Util::first { try_link($l, @$_) } @try;
        if ($ok) {
            push @found, { name => $l->{name}, cflags => $ok->[0], libs => $ok->[1] };
            print "  $l->{name}: found ($ok->[1])\n";
        }
        else {
            print "  $l->{name}: not found; its compression method will be an error at run time\n";
        }
    }
    return @found;
}

sub pkg_config ($name) {
    my $libs = `pkg-config --libs $name 2>/dev/null`;
    return undef unless $? == 0 && defined $libs && $libs =~ /\S/;
    my $cflags = `pkg-config --cflags $name 2>/dev/null` // '';
    chomp($libs, $cflags);
    return [ $cflags =~ s/\A\s+|\s+\z//gr, $libs =~ s/\A\s+|\s+\z//gr ];
}

# Compiles, links and runs a small program with the library.
sub try_link ($l, $cflags, $libs) {
    require File::Temp;
    require ExtUtils::CBuilder;
    my $dir = File::Temp::tempdir(CLEANUP => 1);
    my $src = "$dir/try_$l->{name}.c";
    open my $fh, '>', $src or return 0;
    print $fh "#include <stddef.h>\n#include <$l->{header}>\nint main(void) { $l->{code} }\n";
    close $fh;
    my $cb = ExtUtils::CBuilder->new(quiet => 1);
    open my $olderr, '>&', \*STDERR or return 0;
    open STDERR, '>', File::Spec->devnull;
    my $ok = eval {
        my $obj = $cb->compile(source => $src, extra_compiler_flags => $cflags);
        my $exe = $cb->link_executable(objects => $obj, extra_linker_flags => $libs);
        system($exe) == 0;
    };
    open STDERR, '>&', $olderr;
    return $ok ? 1 : 0;
}
