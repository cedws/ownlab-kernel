// Smoke-test init: boots as PID 1 from an initramfs, checks that the kernel
// has what ownlab's guest init and nested container engines use, prints
// "SMOKE: PASS" or "SMOKE: FAIL" on the serial console, and powers off.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/landlock.h>
#include <linux/netlink.h>
#include <linux/vm_sockets.h>
#include <sched.h>
#include <stdio.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int failed;

static void check(int ok, const char *what) {
	printf("%s %s\n", ok ? "ok  " : "FAIL", what);
	if (!ok)
		failed = 1;
}

static int exists(const char *path) {
	struct stat st;
	return stat(path, &st) == 0;
}

static int file_has_word(const char *path, const char *word) {
	char buf[8192];
	int fd = open(path, O_RDONLY);
	if (fd < 0)
		return 0;
	ssize_t n = read(fd, buf, sizeof buf - 1);
	close(fd);
	if (n <= 0)
		return 0;
	buf[n] = 0;
	for (char *line = strtok(buf, "\n"); line; line = strtok(NULL, "\n")) {
		char *last = strrchr(line, '\t');
		if (strcmp(last ? last + 1 : line, word) == 0)
			return 1;
	}
	return 0;
}

static int can_socket(int domain, int type, int proto) {
	int fd = socket(domain, type, proto);
	if (fd < 0)
		return 0;
	close(fd);
	return 1;
}

// Container engines create every kind of namespace for each container.
static int can_unshare_all(void) {
	pid_t pid = fork();
	if (pid == 0)
		_exit(unshare(CLONE_NEWUSER | CLONE_NEWNS | CLONE_NEWPID | CLONE_NEWNET |
			      CLONE_NEWUTS | CLONE_NEWIPC | CLONE_NEWCGROUP) == 0 ? 0 : 1);
	int status;
	return pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status) &&
	       WEXITSTATUS(status) == 0;
}

// Whether `path` can be opened for writing: 0, or why not.
static int write_error(const char *path) {
	int fd = open(path, O_WRONLY | O_CREAT, 0644);
	if (fd < 0)
		return errno;
	close(fd);
	return 0;
}

// Landlock doesn't only exist, it enforces: a process that allows itself
// writes in one directory can't write in another it could write to before.
static int landlock_enforces(void) {
	mkdir("/allowed", 0755);
	mkdir("/denied", 0755);
	if (write_error("/allowed/before") || write_error("/denied/before"))
		return 0;
	pid_t pid = fork();
	if (pid == 0) {
		struct landlock_ruleset_attr rules = {
			.handled_access_fs = LANDLOCK_ACCESS_FS_WRITE_FILE |
					     LANDLOCK_ACCESS_FS_MAKE_REG,
		};
		int ruleset = syscall(SYS_landlock_create_ruleset, &rules, sizeof rules, 0);
		struct landlock_path_beneath_attr allow = {
			.allowed_access = rules.handled_access_fs,
			.parent_fd = open("/allowed", O_PATH | O_DIRECTORY),
		};
		if (ruleset < 0 || allow.parent_fd < 0 ||
		    syscall(SYS_landlock_add_rule, ruleset, LANDLOCK_RULE_PATH_BENEATH, &allow, 0) ||
		    prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) ||
		    syscall(SYS_landlock_restrict_self, ruleset, 0))
			_exit(1);
		_exit(write_error("/allowed/after") == 0 &&
				      write_error("/denied/before") == EACCES &&
				      write_error("/denied/after") == EACCES
			      ? 0
			      : 1);
	}
	int status;
	return pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status) &&
	       WEXITSTATUS(status) == 0;
}

int main(void) {
	mkdir("/dev", 0755);
	mkdir("/proc", 0755);
	mkdir("/sys", 0755);
	mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
	mount("proc", "/proc", "proc", 0, NULL);
	mount("sysfs", "/sys", "sysfs", 0, NULL);
	setvbuf(stdout, NULL, _IONBF, 0);

	struct utsname u;
	uname(&u);
	printf("ownlab-kernel smoke test: %s %s %s\n", u.sysname, u.release, u.machine);

	const char *filesystems[] = {"erofs", "ext4", "overlay", "fuse", "tmpfs",
				     "cgroup2", "devpts", "mqueue"};
	for (size_t i = 0; i < sizeof filesystems / sizeof *filesystems; i++) {
		char what[64];
		snprintf(what, sizeof what, "filesystem %s", filesystems[i]);
		check(file_has_word("/proc/filesystems", filesystems[i]), what);
	}

	const char *drivers[] = {"virtio_blk", "virtio_net", "virtio_console", "virtio_rng",
				 "virtio_balloon", "virtio_mem", "vmw_vsock_virtio_transport"};
	for (size_t i = 0; i < sizeof drivers / sizeof *drivers; i++) {
		char path[128];
		snprintf(path, sizeof path, "/sys/bus/virtio/drivers/%s", drivers[i]);
		check(exists(path), path);
	}

	check(exists("/dev/hvc0"), "virtio console /dev/hvc0");
	check(exists("/dev/vda"), "virtio disk /dev/vda");
	check(exists("/sys/class/net/eth0"), "virtio network eth0");
	check(exists("/sys/bus/pci/drivers/pvpanic-pci"), "pvpanic-pci driver");
	check(can_socket(AF_VSOCK, SOCK_STREAM, 0), "vsock socket");
	check(can_socket(AF_NETLINK, SOCK_RAW, NETLINK_NETFILTER), "nfnetlink (nf_tables)");
	check(exists("/proc/sys/net/bridge/bridge-nf-call-iptables"), "bridge netfilter");
	check(exists("/proc/net/ip_tables_names"), "iptables");
	check(exists("/dev/net/tun"), "tun");
	check(exists("/dev/fuse"), "fuse device");
	int in = inotify_init1(0);
	check(in >= 0, "inotify");
	if (in >= 0)
		close(in);
	check(exists("/dev/loop-control"), "loop devices");
	check(can_unshare_all(), "unshare every namespace");
	check(landlock_enforces(), "landlock denies what it should");
	// 2024-01-01: the RTC gave the guest the real time.
	check(time(NULL) > 1704067200, "wall clock from the RTC");

	printf("SMOKE: %s\n", failed ? "FAIL" : "PASS");
	sync();
	reboot(RB_POWER_OFF);
	return 0;
}
