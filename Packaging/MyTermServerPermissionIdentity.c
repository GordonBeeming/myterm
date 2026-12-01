// LaunchServices needs an executable in the signed bundle. The launchd jobs
// run the verified server payloads, so opening this identity has no side effects.
int main(void) {
    return 0;
}
