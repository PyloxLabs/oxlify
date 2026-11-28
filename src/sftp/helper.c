#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE
#define SSH_SUPPRESS_DEPRECATED
#define WITH_SERVER

#include <libssh/libssh.h>
#include <libssh/server.h>
#include <libssh/sftp.h>

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MAX_USERS 8192
#define PATHBUF 4096
#define MAX_READ 262144
#define LONG_NAME 350
#define MAX_DIR_ENTRIES 50

#define ALGO_KEY_EXCHANGE "curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256,ecdh-sha2-nistp384,ecdh-sha2-nistp521,diffie-hellman-group18-sha512,diffie-hellman-group16-sha512,diffie-hellman-group-exchange-sha256,diffie-hellman-group14-sha256"
#define ALGO_CIPHERS "chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,aes256-ctr,aes192-ctr,aes128-ctr"
#define ALGO_HMACS "hmac-sha2-256-etm@openssh.com,hmac-sha2-512-etm@openssh.com,hmac-sha2-256,hmac-sha2-512"

struct user {
    char *name;
    char *password;
    char *root;
};

enum handle_type { H_FILE, H_DIR };

struct handle {
    enum handle_type type;
    int fd;
    DIR *dir;
    char *name;
};

static struct user users[MAX_USERS];
static int user_count = 0;

static const char *arg_host = "0.0.0.0";
static int arg_port = 2022;
static const char *arg_users = "/var/lib/oxlify/sftp/users.db";
static const char *arg_host_key = "/var/lib/oxlify/sftp/ssh_host_key";

static void logf_msg(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "oxlify-sftp: ");
    vfprintf(stderr, fmt, ap);
    fprintf(stderr, "\n");
    va_end(ap);
}

static int b64val(int c)
{
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

static char *b64decode(const char *in, size_t inlen)
{
    size_t i = 0;
    size_t o = 0;
    char *out;

    if (inlen == 0 || inlen % 4 != 0) {
        return NULL;
    }

    out = malloc(inlen / 4 * 3 + 1);
    if (out == NULL) {
        return NULL;
    }

    while (i < inlen) {
        int a = b64val((unsigned char)in[i]);
        int b = b64val((unsigned char)in[i + 1]);
        int c = in[i + 2] == '=' ? -2 : b64val((unsigned char)in[i + 2]);
        int d = in[i + 3] == '=' ? -2 : b64val((unsigned char)in[i + 3]);

        if (a < 0 || b < 0) {
            free(out);
            return NULL;
        }

        out[o++] = (char)((a << 2) | (b >> 4));

        if (c != -2) {
            if (c < 0) {
                free(out);
                return NULL;
            }
            out[o++] = (char)(((b & 0x0f) << 4) | (c >> 2));
        }

        if (d != -2) {
            if (d < 0 || c == -2) {
                free(out);
                return NULL;
            }
            out[o++] = (char)(((c & 0x03) << 6) | d);
        }

        i += 4;
    }

    out[o] = '\0';
    return out;
}

static void load_users(const char *path)
{
    FILE *file = fopen(path, "r");
    char *line = NULL;
    size_t cap = 0;
    ssize_t len;

    if (file == NULL) {
        logf_msg("cannot open users file %s", path);
        exit(1);
    }

    while ((len = getline(&line, &cap, file)) != -1) {
        char *sp1;
        char *sp2;
        char *name;
        char *password;
        char *root;

        while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r')) {
            line[--len] = '\0';
        }

        if (len == 0 || line[0] == '#') {
            continue;
        }

        sp1 = strchr(line, ' ');
        if (sp1 == NULL) {
            continue;
        }
        *sp1 = '\0';

        sp2 = strchr(sp1 + 1, ' ');
        if (sp2 == NULL) {
            continue;
        }
        *sp2 = '\0';

        name = b64decode(line, strlen(line));
        password = b64decode(sp1 + 1, strlen(sp1 + 1));
        root = b64decode(sp2 + 1, strlen(sp2 + 1));

        if (name == NULL || password == NULL || root == NULL) {
            free(name);
            free(password);
            free(root);
            continue;
        }

        if (user_count < MAX_USERS) {
            users[user_count].name = name;
            users[user_count].password = password;
            users[user_count].root = root;
            user_count++;
        } else {
            free(name);
            free(password);
            free(root);
        }
    }

    free(line);
    fclose(file);
}

static void reset_users(void)
{
    int i;

    for (i = 0; i < user_count; i++) {
        free(users[i].name);
        free(users[i].password);
        free(users[i].root);
    }

    user_count = 0;
}

static struct user *authenticate(const char *name, const char *password)
{
    int i;

    if (name == NULL || password == NULL) {
        return NULL;
    }

    for (i = 0; i < user_count; i++) {
        if (strcmp(users[i].name, name) == 0 &&
            strcmp(users[i].password, password) == 0) {
            return &users[i];
        }
    }

    return NULL;
}

static int reply_errno(sftp_client_message msg)
{
    int e = errno;
    uint32_t status;

    switch (e) {
    case ENOENT:
    case ENOTDIR:
    case ELOOP:
        status = SSH_FX_NO_SUCH_FILE;
        break;
    case EACCES:
    case EPERM:
        status = SSH_FX_PERMISSION_DENIED;
        break;
    case EEXIST:
        status = SSH_FX_FILE_ALREADY_EXISTS;
        break;
    case ENOSYS:
        status = SSH_FX_OP_UNSUPPORTED;
        break;
    default:
        status = SSH_FX_FAILURE;
        break;
    }

    sftp_reply_status(msg, status, strerror(e));
    return SSH_OK;
}

static void stat_to_attr(const struct stat *st, struct sftp_attributes_struct *attr)
{
    memset(attr, 0, sizeof(*attr));
    attr->flags = SSH_FILEXFER_ATTR_SIZE | SSH_FILEXFER_ATTR_UIDGID |
                  SSH_FILEXFER_ATTR_PERMISSIONS | SSH_FILEXFER_ATTR_ACMODTIME;
    attr->size = (uint64_t)st->st_size;
    attr->uid = (uint32_t)st->st_uid;
    attr->gid = (uint32_t)st->st_gid;
    attr->permissions = (uint32_t)st->st_mode;
    attr->atime = (uint32_t)st->st_atime;
    attr->mtime = (uint32_t)st->st_mtime;
}

static void build_long_name(const char *name, const struct stat *st, char *out, size_t outlen)
{
    char perms[11];
    mode_t mode = st->st_mode;
    char timebuf[64] = {0};

    perms[0] = S_ISDIR(mode) ? 'd' : (S_ISLNK(mode) ? 'l' : '-');
    perms[1] = (mode & 0400) ? 'r' : '-';
    perms[2] = (mode & 0200) ? 'w' : '-';
    perms[3] = (mode & 0100) ? 'x' : '-';
    perms[4] = (mode & 0040) ? 'r' : '-';
    perms[5] = (mode & 0020) ? 'w' : '-';
    perms[6] = (mode & 0010) ? 'x' : '-';
    perms[7] = (mode & 0004) ? 'r' : '-';
    perms[8] = (mode & 0002) ? 'w' : '-';
    perms[9] = (mode & 0001) ? 'x' : '-';
    perms[10] = '\0';

    {
        time_t t = st->st_mtime;
        struct tm tm;
        if (gmtime_r(&t, &tm) != NULL) {
            strftime(timebuf, sizeof(timebuf), "%b %e %H:%M", &tm);
        }
    }

    snprintf(out, outlen, "%s %3u %u %u %8lld %s %s",
             perms,
             (unsigned)st->st_nlink,
             (unsigned)st->st_uid,
             (unsigned)st->st_gid,
             (long long)st->st_size,
             timebuf,
             name);
}

static struct handle *current_handle(sftp_client_message msg, enum handle_type type)
{
    struct handle *handle = sftp_handle(msg->sftp, msg->handle);

    if (handle == NULL || handle->type != type) {
        return NULL;
    }

    return handle;
}

static int process_open(sftp_client_message msg)
{
    const char *filename = msg->filename;
    uint32_t flags = msg->flags;
    mode_t mode = 0666;
    int oflags;
    int fd;
    ssh_string handle_str;
    struct handle *handle;

    if (filename == NULL) {
        sftp_reply_status(msg, SSH_FX_NO_SUCH_FILE, "invalid path");
        return SSH_OK;
    }

    if (msg->attr != NULL && (msg->attr->flags & SSH_FILEXFER_ATTR_PERMISSIONS)) {
        mode = (mode_t)(msg->attr->permissions & 07777);
    }

    if (flags & SSH_FXF_WRITE) {
        oflags = (flags & SSH_FXF_READ) ? O_RDWR : O_WRONLY;
        if (flags & SSH_FXF_APPEND) oflags |= O_APPEND;
        if (flags & SSH_FXF_CREAT) oflags |= O_CREAT;
        if (flags & SSH_FXF_TRUNC) oflags |= O_TRUNC;
        if (flags & SSH_FXF_EXCL) oflags |= O_EXCL;
    } else if (flags & SSH_FXF_READ) {
        oflags = O_RDONLY;
    } else {
        sftp_reply_status(msg, SSH_FX_FAILURE, "invalid open flags");
        return SSH_OK;
    }

    fd = open(filename, oflags, mode);
    if (fd < 0) {
        return reply_errno(msg);
    }

    handle = calloc(1, sizeof(*handle));
    if (handle == NULL) {
        close(fd);
        sftp_reply_status(msg, SSH_FX_FAILURE, "out of memory");
        return SSH_OK;
    }

    handle->type = H_FILE;
    handle->fd = fd;

    handle_str = sftp_handle_alloc(msg->sftp, handle);
    if (handle_str == NULL) {
        free(handle);
        close(fd);
        sftp_reply_status(msg, SSH_FX_FAILURE, "no handle available");
        return SSH_OK;
    }

    sftp_reply_handle(msg, handle_str);
    ssh_string_free(handle_str);
    return SSH_OK;
}

static int process_close(sftp_client_message msg)
{
    struct handle *handle = sftp_handle(msg->sftp, msg->handle);

    if (handle == NULL) {
        sftp_reply_status(msg, SSH_FX_INVALID_HANDLE, "invalid handle");
        return SSH_OK;
    }

    if (handle->type == H_FILE && handle->fd >= 0) {
        close(handle->fd);
    } else if (handle->type == H_DIR && handle->dir != NULL) {
        closedir(handle->dir);
    }

    free(handle->name);
    sftp_handle_remove(msg->sftp, handle);
    free(handle);

    sftp_reply_status(msg, SSH_FX_OK, NULL);
    return SSH_OK;
}

static int process_read(sftp_client_message msg)
{
    struct handle *handle = current_handle(msg, H_FILE);
    uint32_t len = msg->len;
    char *buffer;
    ssize_t nread;

    if (handle == NULL) {
        sftp_reply_status(msg, SSH_FX_INVALID_HANDLE, "invalid handle");
        return SSH_OK;
    }

    if (len == 0 || len > MAX_READ) {
        len = MAX_READ;
    }

    buffer = malloc(len);
    if (buffer == NULL) {
        sftp_reply_status(msg, SSH_FX_FAILURE, "out of memory");
        return SSH_OK;
    }

    nread = pread(handle->fd, buffer, len, (off_t)msg->offset);
    if (nread < 0) {
        free(buffer);
        return reply_errno(msg);
    }

    if (nread == 0) {
        free(buffer);
        sftp_reply_status(msg, SSH_FX_EOF, NULL);
        return SSH_OK;
    }

    sftp_reply_data(msg, buffer, (int)nread);
    free(buffer);
    return SSH_OK;
}

static int process_write(sftp_client_message msg)
{
    struct handle *handle = current_handle(msg, H_FILE);
    const void *data;
    uint32_t len;
    ssize_t nwritten;

    if (handle == NULL) {
        sftp_reply_status(msg, SSH_FX_INVALID_HANDLE, "invalid handle");
        return SSH_OK;
    }

    if (msg->data == NULL) {
        sftp_reply_status(msg, SSH_FX_FAILURE, "missing data");
        return SSH_OK;
    }

    data = ssh_string_data(msg->data);
    len = (uint32_t)ssh_string_len(msg->data);

    nwritten = pwrite(handle->fd, data, len, (off_t)msg->offset);
    if (nwritten < 0 || (uint32_t)nwritten != len) {
        sftp_reply_status(msg, SSH_FX_FAILURE, "write failed");
        return SSH_OK;
    }

    sftp_reply_status(msg, SSH_FX_OK, NULL);
    return SSH_OK;
}

static int process_opendir(sftp_client_message msg)
{
    const char *dirname = msg->filename;
    DIR *dir;
    struct handle *handle;
    ssh_string handle_str;

    if (dirname == NULL) {
        sftp_reply_status(msg, SSH_FX_NO_SUCH_FILE, "invalid path");
        return SSH_OK;
    }

    dir = opendir(dirname);
    if (dir == NULL) {
        return reply_errno(msg);
    }

    handle = calloc(1, sizeof(*handle));
    if (handle == NULL) {
        closedir(dir);
        sftp_reply_status(msg, SSH_FX_FAILURE, "out of memory");
        return SSH_OK;
    }

    handle->type = H_DIR;
    handle->dir = dir;
    handle->name = strdup(dirname);
    if (handle->name == NULL) {
        closedir(dir);
        free(handle);
        sftp_reply_status(msg, SSH_FX_FAILURE, "out of memory");
        return SSH_OK;
    }

    handle_str = sftp_handle_alloc(msg->sftp, handle);
    if (handle_str == NULL) {
        closedir(dir);
        free(handle->name);
        free(handle);
        sftp_reply_status(msg, SSH_FX_FAILURE, "no handle available");
        return SSH_OK;
    }

    sftp_reply_handle(msg, handle_str);
    ssh_string_free(handle_str);
    return SSH_OK;
}

static int process_readdir(sftp_client_message msg)
{
    struct handle *handle = current_handle(msg, H_DIR);
    int entries = 0;
    int i;

    if (handle == NULL) {
        sftp_reply_status(msg, SSH_FX_INVALID_HANDLE, "invalid handle");
        return SSH_OK;
    }

    for (i = 0; i < MAX_DIR_ENTRIES; i++) {
        struct dirent *entry = readdir(handle->dir);
        struct stat st;
        struct sftp_attributes_struct attr;
        char path[PATHBUF];
        char long_name[LONG_NAME];

        if (entry == NULL) {
            break;
        }

        memset(&st, 0, sizeof(st));

        if (snprintf(path, sizeof(path), "%s/%s",
                     strcmp(handle->name, "/") == 0 ? "" : handle->name,
                     entry->d_name) >= (int)sizeof(path)) {
            continue;
        }

        if (lstat(path, &st) == 0) {
            stat_to_attr(&st, &attr);
        } else {
            memset(&attr, 0, sizeof(attr));
        }

        build_long_name(entry->d_name, &st, long_name, sizeof(long_name));
        sftp_reply_names_add(msg, entry->d_name, long_name, &attr);
        entries++;
    }

    if (entries > 0) {
        sftp_reply_names(msg);
    } else {
        sftp_reply_status(msg, SSH_FX_EOF, NULL);
    }

    return SSH_OK;
}

static int process_stat(sftp_client_message msg, int follow)
{
    const char *filename = msg->filename;
    struct stat st;
    struct sftp_attributes_struct attr;

    if (filename == NULL) {
        sftp_reply_status(msg, SSH_FX_NO_SUCH_FILE, "invalid path");
        return SSH_OK;
    }

    if ((follow ? stat(filename, &st) : lstat(filename, &st)) < 0) {
        return reply_errno(msg);
    }

    stat_to_attr(&st, &attr);
    sftp_reply_attr(msg, &attr);
    return SSH_OK;
}

static int process_fstat(sftp_client_message msg)
{
    struct handle *handle = current_handle(msg, H_FILE);
    struct stat st;
    struct sftp_attributes_struct attr;

    if (handle == NULL) {
        sftp_reply_status(msg, SSH_FX_INVALID_HANDLE, "invalid handle");
        return SSH_OK;
    }

    if (fstat(handle->fd, &st) < 0) {
        return reply_errno(msg);
    }

    stat_to_attr(&st, &attr);
    sftp_reply_attr(msg, &attr);
    return SSH_OK;
}

static int process_setstat(sftp_client_message msg)
{
    const char *filename = msg->filename;
    struct sftp_attributes_struct *attr = msg->attr;

    if (filename == NULL || attr == NULL) {
        sftp_reply_status(msg, SSH_FX_NO_SUCH_FILE, "invalid path");
        return SSH_OK;
    }

    if ((attr->flags & SSH_FILEXFER_ATTR_SIZE) && truncate(filename, attr->size) < 0) {
        return reply_errno(msg);
    }

    if ((attr->flags & SSH_FILEXFER_ATTR_PERMISSIONS) && chmod(filename, attr->permissions) < 0) {
        return reply_errno(msg);
    }

    if ((attr->flags & SSH_FILEXFER_ATTR_UIDGID) && chown(filename, attr->uid, attr->gid) < 0) {
        return reply_errno(msg);
    }

    if (attr->flags & SSH_FILEXFER_ATTR_ACMODTIME) {
        struct timeval tv[2];
        tv[0].tv_sec = attr->atime;
        tv[0].tv_usec = 0;
        tv[1].tv_sec = attr->mtime;
        tv[1].tv_usec = 0;
        if (utimes(filename, tv) < 0) {
            return reply_errno(msg);
        }
    }

    sftp_reply_status(msg, SSH_FX_OK, NULL);
    return SSH_OK;
}

static int process_fsetstat(sftp_client_message msg)
{
    struct handle *handle = current_handle(msg, H_FILE);
    struct sftp_attributes_struct *attr = msg->attr;

    if (handle == NULL) {
        sftp_reply_status(msg, SSH_FX_INVALID_HANDLE, "invalid handle");
        return SSH_OK;
    }

    if (attr == NULL) {
        sftp_reply_status(msg, SSH_FX_FAILURE, "missing attributes");
        return SSH_OK;
    }

    if ((attr->flags & SSH_FILEXFER_ATTR_SIZE) && ftruncate(handle->fd, attr->size) < 0) {
        return reply_errno(msg);
    }

    if ((attr->flags & SSH_FILEXFER_ATTR_PERMISSIONS) && fchmod(handle->fd, attr->permissions) < 0) {
        return reply_errno(msg);
    }

    if ((attr->flags & SSH_FILEXFER_ATTR_UIDGID) && fchown(handle->fd, attr->uid, attr->gid) < 0) {
        return reply_errno(msg);
    }

    sftp_reply_status(msg, SSH_FX_OK, NULL);
    return SSH_OK;
}

static int process_remove(sftp_client_message msg)
{
    if (msg->filename == NULL) {
        sftp_reply_status(msg, SSH_FX_NO_SUCH_FILE, "invalid path");
        return SSH_OK;
    }

    if (unlink(msg->filename) < 0) {
        return reply_errno(msg);
    }

    sftp_reply_status(msg, SSH_FX_OK, NULL);
    return SSH_OK;
}

static int process_mkdir(sftp_client_message msg)
{
    mode_t mode = 0777;

    if (msg->filename == NULL) {
        sftp_reply_status(msg, SSH_FX_NO_SUCH_FILE, "invalid path");
        return SSH_OK;
    }

    if (msg->attr != NULL && (msg->attr->flags & SSH_FILEXFER_ATTR_PERMISSIONS)) {
        mode = (mode_t)(msg->attr->permissions & 07777);
    }

    if (mkdir(msg->filename, mode) < 0) {
        return reply_errno(msg);
    }

    sftp_reply_status(msg, SSH_FX_OK, NULL);
    return SSH_OK;
}

static int process_rmdir(sftp_client_message msg)
{
    if (msg->filename == NULL) {
        sftp_reply_status(msg, SSH_FX_NO_SUCH_FILE, "invalid path");
        return SSH_OK;
    }

    if (rmdir(msg->filename) < 0) {
        return reply_errno(msg);
    }

    sftp_reply_status(msg, SSH_FX_OK, NULL);
    return SSH_OK;
}

static int process_rename(sftp_client_message msg)
{
    const char *target;

    if (msg->filename == NULL || msg->data == NULL) {
        sftp_reply_status(msg, SSH_FX_NO_SUCH_FILE, "invalid path");
        return SSH_OK;
    }

    target = sftp_client_message_get_data(msg);
    if (target == NULL) {
        sftp_reply_status(msg, SSH_FX_NO_SUCH_FILE, "invalid path");
        return SSH_OK;
    }

    if (rename(msg->filename, target) < 0) {
        return reply_errno(msg);
    }

    sftp_reply_status(msg, SSH_FX_OK, NULL);
    return SSH_OK;
}

static int process_realpath(sftp_client_message msg)
{
    const char *filename = msg->filename;
    char *resolved;

    if (filename == NULL || filename[0] == '\0') {
        filename = ".";
    }

    resolved = realpath(filename, NULL);
    if (resolved == NULL) {
        return reply_errno(msg);
    }

    sftp_reply_name(msg, resolved, NULL);
    free(resolved);
    return SSH_OK;
}

static int process_readlink(sftp_client_message msg)
{
    char buffer[PATHBUF];
    ssize_t len;

    if (msg->filename == NULL) {
        sftp_reply_status(msg, SSH_FX_NO_SUCH_FILE, "invalid path");
        return SSH_OK;
    }

    len = readlink(msg->filename, buffer, sizeof(buffer) - 1);
    if (len < 0) {
        return reply_errno(msg);
    }

    buffer[len] = '\0';
    sftp_reply_name(msg, buffer, NULL);
    return SSH_OK;
}

static int process_symlink(sftp_client_message msg)
{
    const char *target;
    const char *linkpath = msg->filename;

    if (linkpath == NULL || msg->data == NULL) {
        sftp_reply_status(msg, SSH_FX_NO_SUCH_FILE, "invalid path");
        return SSH_OK;
    }

    target = sftp_client_message_get_data(msg);
    if (target == NULL) {
        sftp_reply_status(msg, SSH_FX_NO_SUCH_FILE, "invalid path");
        return SSH_OK;
    }

    if (symlink(target, linkpath) < 0) {
        return reply_errno(msg);
    }

    sftp_reply_status(msg, SSH_FX_OK, NULL);
    return SSH_OK;
}

static int process_message(sftp_client_message msg)
{
    switch (msg->type) {
    case SSH_FXP_OPEN:
        return process_open(msg);
    case SSH_FXP_CLOSE:
        return process_close(msg);
    case SSH_FXP_READ:
        return process_read(msg);
    case SSH_FXP_WRITE:
        return process_write(msg);
    case SSH_FXP_LSTAT:
        return process_stat(msg, 0);
    case SSH_FXP_STAT:
        return process_stat(msg, 1);
    case SSH_FXP_FSTAT:
        return process_fstat(msg);
    case SSH_FXP_SETSTAT:
        return process_setstat(msg);
    case SSH_FXP_FSETSTAT:
        return process_fsetstat(msg);
    case SSH_FXP_OPENDIR:
        return process_opendir(msg);
    case SSH_FXP_READDIR:
        return process_readdir(msg);
    case SSH_FXP_REMOVE:
        return process_remove(msg);
    case SSH_FXP_MKDIR:
        return process_mkdir(msg);
    case SSH_FXP_RMDIR:
        return process_rmdir(msg);
    case SSH_FXP_RENAME:
        return process_rename(msg);
    case SSH_FXP_REALPATH:
        return process_realpath(msg);
    case SSH_FXP_READLINK:
        return process_readlink(msg);
    case SSH_FXP_SYMLINK:
        return process_symlink(msg);
    default:
        sftp_reply_status(msg, SSH_FX_OP_UNSUPPORTED, "unsupported operation");
        return SSH_OK;
    }
}

static void handle_session(ssh_session session)
{
    ssh_message message;
    ssh_channel channel = NULL;
    sftp_session sftp = NULL;
    struct user *user = NULL;
    int authenticated = 0;
    int got_channel = 0;
    int got_subsystem = 0;

    if (ssh_handle_key_exchange(session) != SSH_OK) {
        return;
    }

    reset_users();
    load_users(arg_users);

    ssh_set_auth_methods(session, SSH_AUTH_METHOD_PASSWORD);

    while (!authenticated) {
        message = ssh_message_get(session);
        if (message == NULL) {
            return;
        }

        if (ssh_message_type(message) == SSH_REQUEST_AUTH &&
            ssh_message_subtype(message) == SSH_AUTH_METHOD_PASSWORD) {
            const char *name = ssh_message_auth_user(message);
            const char *password = ssh_message_auth_password(message);

            user = authenticate(name, password);
            if (user != NULL) {
                authenticated = 1;
                ssh_message_auth_reply_success(message, 0);
            } else {
                ssh_message_auth_set_methods(message, SSH_AUTH_METHOD_PASSWORD);
                ssh_message_reply_default(message);
            }
        } else {
            ssh_message_auth_set_methods(message, SSH_AUTH_METHOD_PASSWORD);
            ssh_message_reply_default(message);
        }

        ssh_message_free(message);
    }

    if (user != NULL && user->root[0] != '\0') {
        if (geteuid() != 0 || chroot(user->root) != 0 || chdir("/") != 0) {
            logf_msg("cannot confine session to %s", user->root);
            return;
        }
    }

    while (!got_channel) {
        message = ssh_message_get(session);
        if (message == NULL) {
            return;
        }

        if (ssh_message_type(message) == SSH_REQUEST_CHANNEL_OPEN &&
            ssh_message_subtype(message) == SSH_CHANNEL_SESSION) {
            channel = ssh_message_channel_request_open_reply_accept(message);
            got_channel = channel != NULL;
        } else {
            ssh_message_reply_default(message);
        }

        ssh_message_free(message);
    }

    while (!got_subsystem) {
        message = ssh_message_get(session);
        if (message == NULL) {
            return;
        }

        if (ssh_message_type(message) == SSH_REQUEST_CHANNEL &&
            ssh_message_subtype(message) == SSH_CHANNEL_REQUEST_SUBSYSTEM) {
            const char *subsystem = ssh_message_channel_request_subsystem(message);

            if (subsystem != NULL && strcmp(subsystem, "sftp") == 0) {
                got_subsystem = 1;
                ssh_message_channel_request_reply_success(message);
                ssh_message_free(message);
                break;
            }
        }

        ssh_message_reply_default(message);
        ssh_message_free(message);
    }

    if (!got_subsystem) {
        return;
    }

    sftp = sftp_server_new(session, channel);
    if (sftp == NULL) {
        return;
    }

    if (sftp_server_init(sftp) != 0) {
        sftp_server_free(sftp);
        return;
    }

    {
        sftp_client_message msg;
        while ((msg = sftp_get_client_message(sftp)) != NULL) {
            process_message(msg);
            sftp_client_message_free(msg);
        }
    }

    sftp_server_free(sftp);
}

static void reap_children(int signo)
{
    (void)signo;
    while (waitpid(-1, NULL, WNOHANG) > 0) {
    }
}

static void ensure_host_key(const char *path)
{
    ssh_key key = NULL;
    int rc;

    if (access(path, R_OK) == 0) {
        return;
    }

    rc = ssh_pki_generate(SSH_KEYTYPE_ED25519, 0, &key);
    if (rc != SSH_OK) {
        rc = ssh_pki_generate(SSH_KEYTYPE_RSA, 3072, &key);
    }
    if (rc != SSH_OK) {
        logf_msg("cannot generate host key");
        exit(1);
    }

    rc = ssh_pki_export_privkey_file(key, NULL, NULL, NULL, path);
    ssh_key_free(key);
    if (rc != SSH_OK) {
        logf_msg("cannot write host key to %s", path);
        exit(1);
    }

    chmod(path, 0600);
}

static const char *option_value(int argc, char **argv, const char *name)
{
    int i;

    for (i = 1; i < argc - 1; i++) {
        if (strcmp(argv[i], name) == 0) {
            return argv[i + 1];
        }
    }

    return NULL;
}

int main(int argc, char **argv)
{
    ssh_bind sshbind;
    struct sigaction sa;
    const char *value;
    int verbosity = SSH_LOG_NOLOG;
    int port = arg_port;
    int disable_config = 0;

    value = option_value(argc, argv, "--host");
    if (value != NULL) arg_host = value;

    value = option_value(argc, argv, "--port");
    if (value != NULL) arg_port = atoi(value);

    value = option_value(argc, argv, "--users");
    if (value != NULL) arg_users = value;

    value = option_value(argc, argv, "--host-key");
    if (value != NULL) arg_host_key = value;

    load_users(arg_users);

    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = reap_children;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_RESTART | SA_NOCLDSTOP;
    if (sigaction(SIGCHLD, &sa, NULL) != 0) {
        logf_msg("failed to install SIGCHLD handler");
        return 1;
    }

    if (ssh_init() != SSH_OK) {
        logf_msg("ssh_init failed");
        return 1;
    }

    ensure_host_key(arg_host_key);

    sshbind = ssh_bind_new();
    if (sshbind == NULL) {
        logf_msg("ssh_bind_new failed");
        return 1;
    }

    port = arg_port;
    ssh_bind_options_set(sshbind, SSH_BIND_OPTIONS_BINDADDR, arg_host);
    ssh_bind_options_set(sshbind, SSH_BIND_OPTIONS_BINDPORT, &port);
    ssh_bind_options_set(sshbind, SSH_BIND_OPTIONS_HOSTKEY, arg_host_key);
    ssh_bind_options_set(sshbind, SSH_BIND_OPTIONS_LOG_VERBOSITY, &verbosity);
    ssh_bind_options_set(sshbind, SSH_BIND_OPTIONS_PROCESS_CONFIG, &disable_config);
    ssh_bind_options_set(sshbind, SSH_BIND_OPTIONS_KEY_EXCHANGE, ALGO_KEY_EXCHANGE);
    ssh_bind_options_set(sshbind, SSH_BIND_OPTIONS_CIPHERS_C_S, ALGO_CIPHERS);
    ssh_bind_options_set(sshbind, SSH_BIND_OPTIONS_CIPHERS_S_C, ALGO_CIPHERS);
    ssh_bind_options_set(sshbind, SSH_BIND_OPTIONS_HMAC_C_S, ALGO_HMACS);
    ssh_bind_options_set(sshbind, SSH_BIND_OPTIONS_HMAC_S_C, ALGO_HMACS);

    if (ssh_bind_listen(sshbind) != SSH_OK) {
        logf_msg("listen on %s:%d failed: %s", arg_host, port, ssh_get_error(sshbind));
        ssh_bind_free(sshbind);
        return 1;
    }

    logf_msg("listening on %s:%d", arg_host, port);

    for (;;) {
        ssh_session session = ssh_new();
        pid_t pid;

        if (session == NULL) {
            continue;
        }

        if (ssh_bind_accept(sshbind, session) != SSH_OK) {
            ssh_free(session);
            continue;
        }

        ssh_options_set(session, SSH_OPTIONS_KEY_EXCHANGE, ALGO_KEY_EXCHANGE);
        ssh_options_set(session, SSH_OPTIONS_CIPHERS_C_S, ALGO_CIPHERS);
        ssh_options_set(session, SSH_OPTIONS_CIPHERS_S_C, ALGO_CIPHERS);
        ssh_options_set(session, SSH_OPTIONS_HMAC_C_S, ALGO_HMACS);
        ssh_options_set(session, SSH_OPTIONS_HMAC_S_C, ALGO_HMACS);

        pid = fork();

        if (pid == 0) {
            ssh_bind_free(sshbind);
            handle_session(session);
            ssh_disconnect(session);
            ssh_free(session);
            exit(0);
        }

        if (pid < 0) {
            logf_msg("fork failed");
            ssh_disconnect(session);
        }

        ssh_free(session);
    }

    ssh_bind_free(sshbind);
    ssh_finalize();
    return 0;
}
