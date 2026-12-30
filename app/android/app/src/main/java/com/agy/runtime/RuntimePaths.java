package com.agy.runtime;

import android.content.Context;

import java.io.File;

/**
 * All paths for the embedded Antigravity core, isolated under
 * {@code <filesDir>/agy-home} so nothing collides with dsh-Go's Ubuntu rootfs.
 * Assets are bundled under {@code assets/agy/runtime} and {@code assets/agy/web}.
 */
public final class RuntimePaths {

    public static final String HOME_SUBDIR = "agy-home";

    public static final String RUNTIME_ASSET = "agy/runtime";
    public static final String WEB_ASSET = "agy/web";
    public static final String MANIFEST_ASSET = "agy/runtime/manifest.json";
    public static final String SEED_ASSET = "agy/runtime/seed";

    public static final String RUNTIME_DIR = "runtime";
    public static final String WEB_DIR = "web";
    public static final String BIN_DIR = "runtime/bin";
    public static final String LIB_DIR = "runtime/lib";
    public static final String CERT_REL = "runtime/certs/ca-certificates.crt";

    public static final String RUNTIME_MARKER = ".ready";
    public static final String WEB_MARKER = ".ready";

    public static final String LOADER_NAME = "ld-linux-aarch64.so.1";
    public static final String CORE_NAME = "language_server";

    public static final String GEMINI_DIR = ".gemini";
    public static final String APP_DATA_DIR_NAME = "antigravity-app";
    public static final String CONFIG_PROJECTS = "config/projects";

    private final Context appContext;

    public RuntimePaths(Context context) {
        this.appContext = context.getApplicationContext();
    }

    public static File homeDir(Context context) {
        File dir = new File(context.getFilesDir(), HOME_SUBDIR);
        if (!dir.exists()) {
            dir.mkdirs();
        }
        return dir;
    }

    public File getHomeDir() {
        return homeDir(appContext);
    }

    public File getRuntimeDir() {
        return new File(getHomeDir(), RUNTIME_DIR);
    }

    public File getWebDir() {
        return new File(getHomeDir(), WEB_DIR);
    }

    public File getBinDir() {
        return new File(getHomeDir(), BIN_DIR);
    }

    public File getLibDir() {
        return new File(getHomeDir(), LIB_DIR);
    }

    public File getCertFile() {
        return new File(getHomeDir(), CERT_REL);
    }

    public File getGeminiDir() {
        return new File(getHomeDir(), GEMINI_DIR);
    }

    public File getAppDataDir() {
        return new File(getGeminiDir(), APP_DATA_DIR_NAME);
    }

    public File getProjectsDir() {
        return new File(getGeminiDir(), CONFIG_PROJECTS);
    }
}
