package com.agy;

/**
 * Embedded Antigravity runtime constants inside dsh-Go.
 * Core & native voice engine derived from https://github.com/Yhoanes/antigravity-android
 * (Non-Commercial & Mandatory Attribution; see third_party/antigravity-android/).
 */
public final class BuildConfig {
    private BuildConfig() {}

    public static final int PORT = 45157;
    public static final int PORT_DEV = 45158;
    public static final String CORE_VERSION = "2.43.9";
    public static final String OAUTH_SCHEME = "antigravity";
    public static final String APP_NAME = "Antigravity";
    public static final int MIN_API = 26;
}
