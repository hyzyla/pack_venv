// Thin C wrapper around patchelf's internals.
// We #include patchelf.cc directly and call patchElf() after setting the
// relevant globals, bypassing CLI arg parsing entirely.

// Rename patchelf's main() so it doesn't conflict with Zig's entry point.
#define main patchelf_main
#include "patchelf.cc"
#undef main

#include <unistd.h>

// Reset all patchelf global state between invocations.
static void resetPatchelfState()
{
    debugMode = false;
    forceRPath = false;
    fileNames.clear();
    outputFileName.clear();
    alwaysWrite = false;
#ifdef DEFAULT_PAGESIZE
    forcedPageSize = DEFAULT_PAGESIZE;
#else
    forcedPageSize = -1;
#endif
    noSort = false;
    printInterpreter = false;
    printOsAbi = false;
    setOsAbi = false;
    newOsAbi.clear();
    printSoname = false;
    setSoname = false;
    newSoname.clear();
    newInterpreter.clear();
    shrinkRPath = false;
    allowedRpathPrefixes.clear();
    removeRPath = false;
    setRPath = false;
    addRPath = false;
    addDebugTag = false;
    renameDynamicSymbols = false;
    printRPath = false;
    newRPath.clear();
    neededLibsToRemove.clear();
    neededLibsToReplace.clear();
    neededLibsToAdd.clear();
    symbolsToClearVersion.clear();
    symbolsToRename.clear();
    symbolsToRenameKeys.clear();
    printNeeded = false;
    noDefaultLib = false;
    printExecstack = false;
    clearExecstack = false;
    setExecstack = false;
}

extern "C" {

int patchelf_set_rpath(const char* filename, const char* rpath, int force)
{
    resetPatchelfState();
    forceRPath = (force != 0);
    setRPath = true;
    newRPath = rpath;
    fileNames.push_back(filename);

    try {
        patchElf();
        return 0;
    } catch (std::exception& e) {
        fprintf(stderr, "patchelf: %s\n", e.what());
        return 1;
    }
}

int patchelf_get_rpath(const char* filename, char* buf, int buf_size)
{
    resetPatchelfState();
    printRPath = true;
    fileNames.push_back(filename);

    // Capture stdout via pipe
    int saved = dup(STDOUT_FILENO);
    int pipefd[2];
    if (pipe(pipefd) != 0) { dup2(saved, STDOUT_FILENO); close(saved); return 1; }
    dup2(pipefd[1], STDOUT_FILENO);
    close(pipefd[1]);

    int rc;
    try {
        patchElf();
        rc = 0;
    } catch (std::exception& e) {
        rc = 1;
    }

    fflush(stdout);
    dup2(saved, STDOUT_FILENO);
    close(saved);

    int n = read(pipefd[0], buf, buf_size - 1);
    close(pipefd[0]);
    if (n < 0) n = 0;
    buf[n] = '\0';

    // Trim trailing whitespace
    while (n > 0 && (buf[n-1] == '\n' || buf[n-1] == '\r' || buf[n-1] == ' ')) {
        buf[--n] = '\0';
    }

    return rc;
}

} // extern "C"
