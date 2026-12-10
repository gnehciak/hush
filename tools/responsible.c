// Prints the pid responsible for each pid given (the app a WebKit helper process belongs to).
#include <stdio.h>
#include <stdlib.h>
#include <sys/types.h>
extern pid_t responsibility_get_pid_responsible_for_pid(pid_t);
int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        pid_t p = atoi(argv[i]);
        printf("%d %d\n", p, responsibility_get_pid_responsible_for_pid(p));
    }
    return 0;
}
