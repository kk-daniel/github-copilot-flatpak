#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#include <glib.h>

#define HELPER "github-app-host-spawn"
#define INVOCATION_VAR "GITHUB_APP_FLATPAK_INVOCATION"
#define FLATPAK_SPAWN "/usr/bin/flatpak-spawn"

static int spawn(char **args)
{
    execv(FLATPAK_SPAWN, args);
    int status = errno == ENOENT ? 127 : 126;
    perror(FLATPAK_SPAWN);
    return status;
}

/* Copilot supplies flatpak-spawn's arguments followed by a second helper
 * invocation: -- /path/to/github-app-host-spawn [--env-file FILE]
 * [--exec|--preserve-descendants] -- COMMAND [ARG ...].
 */
static char **host_helper_args(char **args)
{
    if (!args[0] || strcmp(args[0], "--host") != 0)
        return NULL;

    for (char **arg = args + 1; *arg; arg++) {
        if (strcmp(*arg, "--") == 0) {
            const char *path = arg[1];
            if (path && path[0] == '/' && g_str_has_suffix(path, "/" HELPER))
                return arg + 2;
            break;
        }
        if ((*arg)[0] != '-')
            break;
    }
    return NULL;
}

static int run_host_command(char **outer, char **inner)
{
    const char *env_path = NULL;
    if (*inner && strcmp(*inner, "--env-file") == 0) {
        env_path = inner[1];
        if (!env_path || !*env_path) {
            fputs(HELPER ": --env-file requires a path\n", stderr);
            return 2;
        }
        inner += 2;
    }

    // The outer --watch-bus flag carries Copilot's lifetime choice.
    if (*inner && (strcmp(*inner, "--exec") == 0 ||
                   strcmp(*inner, "--preserve-descendants") == 0))
        inner++;

    if (!*inner || strcmp(*inner, "--") != 0 || !inner[1] || !*inner[1]) {
        fputs(HELPER ": missing command or unsupported helper arguments\n", stderr);
        return 2;
    }

    g_autoptr(GPtrArray) args = g_ptr_array_new();
    g_ptr_array_add(args, "flatpak-spawn");
    for (char **arg = outer; strcmp(*arg, "--") != 0; arg++)
        g_ptr_array_add(args, *arg);

    g_autofree char *env_option = NULL;
    if (env_path) {
        // Keep values out of argv and let flatpak-spawn read the file in this
        // sandbox, where Copilot created it.
        int file = open(env_path, O_RDONLY | O_CLOEXEC);
        if (file < 0) {
            perror(HELPER ": open environment file");
            return 2;
        }
        int fd = fcntl(file, F_DUPFD, STDERR_FILENO + 1);
        if (fd < 0) {
            perror(HELPER ": pass environment file descriptor");
            close(file);
            return 2;
        }
        close(file);
        env_option = g_strdup_printf("--env-fd=%d", fd);
        g_ptr_array_add(args, env_option);
    }

    for (char **arg = inner; *arg; arg++)
        g_ptr_array_add(args, *arg);
    g_ptr_array_add(args, NULL);
    return spawn((char **)args->pdata);
}

static int run_invocation_file(void)
{
    const char *path = g_getenv(INVOCATION_VAR);
    g_autofree char *data = NULL;
    g_autoptr(GError) error = NULL;
    gsize length;
    if (!path || !*path) {
        fputs(HELPER ": " INVOCATION_VAR " is required\n", stderr);
        return 2;
    }
    if (!g_file_get_contents(path, &data, &length, &error)) {
        fprintf(stderr, HELPER ": %s\n", error->message);
        return 2;
    }
    if (length == 0 || data[length - 1] != '\0') {
        fputs(HELPER ": expected NUL-terminated invocation arguments\n", stderr);
        return 2;
    }

    g_autoptr(GPtrArray) args = g_ptr_array_new();
    for (char *arg = data; arg < data + length; arg += strlen(arg) + 1)
        g_ptr_array_add(args, arg);
    g_ptr_array_add(args, NULL);

    char **outer = (char **)args->pdata;
    char **inner = host_helper_args(outer);
    if (!inner) {
        fputs(HELPER ": expected a Flatpak host helper invocation\n", stderr);
        return 2;
    }
    g_unsetenv(INVOCATION_VAR);
    return run_host_command(outer, inner);
}

int main(int argc, char **argv)
{
    g_autofree char *name = g_path_get_basename(argv[0]);
    if (strcmp(name, "flatpak-spawn") == 0) {
        // Copilot's PTY and shell probe also call flatpak-spawn via PATH.
        // Preserve ordinary Flatpak requests, including nested sandboxes.
        char **inner = host_helper_args(argv + 1);
        return inner ? run_host_command(argv + 1, inner) : spawn(argv);
    }

    if (argc == 2 && strcmp(argv[1], "--flatpak-spawn") == 0)
        return run_invocation_file();

    fputs(HELPER ": expected --flatpak-spawn\n", stderr);
    return 2;
}
