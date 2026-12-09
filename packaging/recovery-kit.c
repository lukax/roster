// Offline repair with pinned directory descriptors. Missing files are add-only;
// refreshing an obsolete kit exchanges whole directories and preserves the old one.
#define _DARWIN_C_SOURCE
#include <copyfile.h>
#include <dirent.h>
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <removefile.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <unistd.h>

#define APP "Roster.app"
#define READ (O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
#define DIRFLAGS (READ | O_DIRECTORY)
#define ATTR "local.roster.recovery-verified.v1"
static const char *names[] = {"install.sh", "restore.command", "runtime.sh"};
static int stage_parent = -1;
static char staging[64];

static void cleanup(void) {
    if (stage_parent >= 0 && removefileat(stage_parent, staging, NULL, REMOVEFILE_RECURSIVE))
        warn("Remove the private recovery stage manually: %s", staging);
}

static int directory(int parent, const char *name, bool create) {
    if (parent < 0) return -1;
    int fd = openat(parent, name, DIRFLAGS);
    if (fd >= 0) return fd;
    if (errno != ENOENT) err(1, "Check the directory (links are not allowed): %s", name);
    if (!create) return -1;
    if (mkdirat(parent, name, 0700) && errno != EEXIST) err(1, "Cannot create %s", name);
    fd = openat(parent, name, DIRFLAGS);
    if (fd < 0) err(1, "Cannot safely open %s", name);
    return fd;
}

static int regular(int dir, const char *name, bool optional) {
    if (dir < 0 && optional) return -1;
    struct stat st;
    if (fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW)) {
        if (optional && errno == ENOENT) return -1;
        err(1, "Cannot inspect %s", name);
    }
    if (!S_ISREG(st.st_mode)) errx(1, "Not a plain file: %s. Move it aside and retry.", name);
    int fd = openat(dir, name, READ);
    if (fd < 0 || fstat(fd, &st)) err(1, "Cannot safely read %s", name);
    if (!S_ISREG(st.st_mode) || st.st_nlink != 1 || (!optional && st.st_size <= 0))
        errx(1, "Linked, unsafe or empty required file: %s. Move it aside and retry.", name);
    return fd;
}

static struct stat info(int fd) {
    struct stat st;
    if (fstat(fd, &st)) err(1, "Unable to inspect an open recovery item");
    return st;
}

static bool identical(int a, int b) {
    struct stat sa = info(a), sb = info(b);
    if (sa.st_size != sb.st_size) return false;
    char x[4096], y[sizeof x];
    for (off_t offset = 0; offset < sa.st_size;) {
        size_t n = (size_t)(sa.st_size - offset);
        if (n > sizeof x) n = sizeof x;
        if (pread(a, x, n, offset) != (ssize_t)n || pread(b, y, n, offset) != (ssize_t)n || memcmp(x, y, n)) return false;
        offset += n;
    }
    return true;
}

// A local observation, not a publisher signature. Stored on the directory so
// recording it never mutates an existing archive. ctime catches edits even
// when mtime is restored. Renaming the enclosing kit/app changes neither file.
static void receipt(char out[256], int seal, int zip) {
    struct stat a = info(seal), z = info(zip);
    snprintf(out, 256, "%d:%llu:%lld:%ld;%d:%llu:%lld:%lld:%ld",
        (int)a.st_dev, (unsigned long long)a.st_ino, (long long)a.st_ctimespec.tv_sec, a.st_ctimespec.tv_nsec,
        (int)z.st_dev, (unsigned long long)z.st_ino, (long long)z.st_size, (long long)z.st_ctimespec.tv_sec, z.st_ctimespec.tv_nsec);
}

static void stamp(int kit, int seal, int zip) {
    char text[256]; receipt(text, seal, zip);
    if (fsetxattr(kit, ATTR, text, strlen(text), 0, 0)) err(1, "Cannot record verified ZIP identity; reinstall the kit on a local volume supporting extended attributes");
}

static int seal_file(int app) {
    int dir = directory(app, "Contents/_CodeSignature", false);
    if (dir < 0) errx(1, "Missing app signature; restore the complete app.");
    int fd = regular(dir, "CodeResources", false);
    close(dir);
    return fd;
}

static bool matches_stamp(int kit, int seal, int zip) {
    char expected[256], actual[256]; receipt(expected, seal, zip);
    ssize_t n = fgetxattr(kit, ATTR, actual, sizeof actual, 0, 0);
    if (n < 0 && errno != ENOATTR && errno != ERANGE) err(1, "Cannot read the recovery verification record");
    return n == (ssize_t)strlen(expected) && !memcmp(expected, actual, (size_t)n);
}

static DIR *listing(int fd) {
    int d = openat(fd, ".", DIRFLAGS);
    DIR *dir = d < 0 ? NULL : fdopendir(d);
    if (!dir) err(1, "Cannot inspect recovery directory");
    return dir;
}

static const char *next(DIR *d) {
    struct dirent *e;
    do {
        errno = 0; e = readdir(d);
        if (!e) { if (errno) err(1, "Cannot read directory"); return NULL; }
    } while (!strcmp(e->d_name, ".") || !strcmp(e->d_name, ".."));
    return e->d_name;
}

static void known_entries(int fd, bool packaging) {
    if (fd < 0) return;
    DIR *d = listing(fd);
    const char *name;
    while ((name = next(d))) {
        if (!strcmp(name, ".DS_Store")) {
            struct stat st;
            if (!fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) && S_ISREG(st.st_mode)) continue;
        } else if (packaging ? !strcmp(name, "runtime.sh") : (!strcmp(name, "install.sh") || !strcmp(name, "restore.command") || !strcmp(name, "packaging") || !strcmp(name, "recovery.zip"))) continue;
        errx(1, "Unexpected Recovery entry: %s. Preserve it elsewhere before retrying.", name);
    }
    closedir(d);
}

static void run(int dir, const char *const args[]) {
    pid_t pid = fork();
    if (pid < 0) err(1, "Cannot run %s", args[0]);
    if (!pid) {
        if (fchdir(dir)) _exit(126);
        execve(args[0], (char *const *)args, (char *const[]){"PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C", NULL});
        _exit(127);
    }
    int status;
    while (waitpid(pid, &status, 0) < 0) if (errno != EINTR) err(1, "Cannot wait for %s", args[0]);
    if (!WIFEXITED(status) || WEXITSTATUS(status)) errx(1, "%s failed. Restore the installed app from a trusted offline kit and retry.", args[0]);
}

static void verify(int dir, const char *name) {
    run(dir, (const char *[]){"/usr/bin/codesign", "--verify", "--strict", "--deep", "-R", "=identifier \"local.roster.model-controls\"", name, NULL});
}

static void copy_file(int src, int dest, const char *name, mode_t mode) {
    int fd = openat(dest, name, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd < 0 || fcopyfile(src, fd, NULL, COPYFILE_DATA) || fchmod(fd, mode & 0777) || close(fd)) err(1, "Cannot stage %s", name);
}

// Snapshot only real directories and ordinary files. ditto never sees an
// untrusted archive or a live, potentially replaced installation path.
static void snapshot(int src, int dest) {
    DIR *dir = listing(src);
    const char *name;
    while ((name = next(dir))) {
        struct stat st;
        if (fstatat(src, name, &st, AT_SYMLINK_NOFOLLOW)) err(1, "Cannot inspect %s", name);
        if (S_ISDIR(st.st_mode)) {
            int from = directory(src, name, false);
            if (from < 0 || mkdirat(dest, name, 0755)) err(1, "Cannot snapshot %s", name);
            int to = directory(dest, name, false);
            if (to < 0) err(1, "Cannot open staged directory %s", name);
            snapshot(from, to); close(to); close(from);
        } else if (S_ISREG(st.st_mode)) {
            int from = openat(src, name, READ);
            if (from < 0 || !S_ISREG(info(from).st_mode)) errx(1, "Unsafe app resource: %s. Restore a complete installation.", name);
            if (fclonefileat(from, dest, name, CLONE_NOOWNERCOPY)) {
                if (errno != ENOTSUP && errno != EXDEV) err(1, "Cannot snapshot %s", name);
                copy_file(from, dest, name, st.st_mode);
            }
            close(from);
        } else errx(1, "Refusing to archive a link or special file: %s. Restore a complete installation.", name);
    }
    closedir(dir);
}

static int support_dir(int home, bool create) {
    int lib = directory(home, "Library", create);
    int support = directory(lib, "Application Support", create);
    int base = directory(support, "Local Models", create);
    if (lib >= 0) close(lib);
    if (support >= 0) close(support);
    return base;
}

static void lock_dir(int fd) {
    if (flock(fd, LOCK_EX | LOCK_NB)) err(1, "Another recovery check may be active. Retry after it finishes");
}

static void publish(int stage, const char *name, int dest) {
    if (renameatx_np(stage, name, dest, name, RENAME_EXCL)) err(1, "Cannot add %s without overwriting. Inspect Recovery and retry", name);
}

int main(int argc, char **argv) {
    umask(022);
    // Used only by the installer, after verifying the exact extracted ZIP in
    // its private installation stage. No untrusted kit executable is invoked.
    if (argc == 4 && !strcmp(argv[1], "--record-verified")) {
        int app = open(argv[2], DIRFLAGS), kit = open(argv[3], DIRFLAGS);
        if (app < 0 || kit < 0) err(1, "Cannot open private installation stage");
        stamp(kit, seal_file(app), regular(kit, "recovery.zip", false));
        return 0;
    }
    const char *home_path = getenv("HOME"); char expected[PATH_MAX];
    if (argc != 2 || !home_path || *home_path != '/' || snprintf(expected, sizeof expected, "%s/Applications/" APP, home_path) >= (int)sizeof expected || strcmp(expected, argv[1]))
        errx(2, "Use the verified app installed in ~/Applications.");
    int home = open(home_path, DIRFLAGS), app = open(argv[1], DIRFLAGS);
    if (home < 0 || app < 0) err(1, "Cannot open the installed app or home without following links");
    int seal = seal_file(app), source[3];
    int assets_dir = directory(app, "Contents/Resources/RecoveryKit", false);
    if (assets_dir < 0) errx(1, "Missing bundled recovery assets; restore the complete app.");
    int pkg_assets = directory(assets_dir, "packaging", false);
    if (pkg_assets < 0) errx(1, "Missing bundled packaging assets; restore the complete app.");
    for (int i = 0; i < 3; i++) source[i] = regular(i == 2 ? pkg_assets : assets_dir, names[i], false);
    int base = support_dir(home, false);
    bool verified = false;
    if (base < 0) { verify(app, "."); verified = true; base = support_dir(home, true); }
    lock_dir(base);
    int kit = directory(base, "Recovery", false), pkg = directory(kit, "packaging", false);
    known_entries(kit, false); known_entries(pkg, true);
    int zip = regular(kit, "recovery.zip", true);
    bool refresh = zip >= 0 && (!info(zip).st_size || !matches_stamp(kit, seal, zip));
    bool missing[3]; int count = zip < 0;
    for (int i = 0; i < 3; i++) {
        int fd = regular(i == 2 ? pkg : kit, names[i], true);
        missing[i] = fd < 0; count += missing[i];
        if (fd < 0) continue;
        if (!refresh && (!identical(fd, source[i]) || (i == 1 && !(info(fd).st_mode & S_IXUSR)))) refresh = true;
        close(fd);
    }
    if (!count && !refresh) { puts("Recovery kit ready."); return 0; }
    if (!verified) verify(app, ".");
    snprintf(staging, sizeof staging, ".recovery-repair.%08x%08x", arc4random(), arc4random());
    if (mkdirat(base, staging, 0700)) err(1, "Cannot create private recovery stage");
    stage_parent = base; atexit(cleanup);
    int stage = directory(base, staging, false);
    if (stage < 0) err(1, "Cannot open private recovery stage");
    for (int i = 0; i < 3; i++) if (refresh || missing[i]) copy_file(source[i], stage, names[i], info(source[i]).st_mode);
    if (refresh || zip < 0) {
        if (mkdirat(stage, APP, 0755)) err(1, "Cannot stage recovery app");
        int copy = directory(stage, APP, false);
        snapshot(app, copy); close(copy);
        verify(stage, APP);
        run(stage, (const char *[]){"/usr/bin/ditto", "-c", "-k", "--norsrc", "--keepParent", APP, "recovery.zip", NULL});
        run(stage, (const char *[]){"/usr/bin/unzip", "-tqq", "recovery.zip", NULL});
    }
    // For a refresh, assemble and stamp the complete replacement privately.
    int dest = refresh ? directory(stage, "Recovery", true) : kit;
    if (dest < 0) dest = directory(base, "Recovery", true);
    int dest_pkg = refresh || pkg < 0 ? directory(dest, "packaging", true) : pkg;
    for (int i = 0; i < 3; i++) if (refresh || missing[i]) publish(stage, names[i], i == 2 ? dest_pkg : dest);
    if (refresh || zip < 0) {
        // Pin the staged file before publication; never stamp a competing ZIP.
        zip = regular(stage, "recovery.zip", false);
        publish(stage, "recovery.zip", dest);
        stamp(dest, seal, zip);
    }
    if (refresh) {
        struct stat pinned = info(kit), live;
        if (fstatat(base, "Recovery", &live, AT_SYMLINK_NOFOLLOW) ||
            live.st_dev != pinned.st_dev || live.st_ino != pinned.st_ino)
            errx(1, "Recovery moved during repair; check again.");
        if (renameatx_np(stage, "Recovery", base, "Recovery", RENAME_SWAP))
            err(1, "Cannot exchange the recovery kits; existing files are unchanged");
        // The stage now holds user data. Never recursively clean it until that
        // directory has been moved intact to a non-overwriting backup name.
        stage_parent = -1;
        char backup[64];
        snprintf(backup, sizeof backup, "Recovery Backup-%08x%08x", arc4random(), arc4random());
        if (renameatx_np(stage, "Recovery", base, backup, RENAME_EXCL))
            err(1, "New kit ready; previous kit preserved at %s/Recovery", staging);
        stage_parent = base;
        printf("Recovery kit refreshed from the verified installed app. Previous kit preserved beside it in %s.\n", backup);
        return 0;
    }
    printf("Repaired %d missing local recovery file%s from the verified installed app.\n", count, count == 1 ? "" : "s");
    return 0;
}
