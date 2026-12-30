package com.agy.runtime;

import java.util.concurrent.atomic.AtomicBoolean;

/** No-op in dsh-Go: dsh-Go provides its own Ubuntu 24.04 rootfs instead of the Termux bootstrap. */
public final class EnvInstallScheduler {
    private EnvInstallScheduler() {}

    public static void schedule(final RuntimeManager rm, final AtomicBoolean started) {
        started.set(true);
    }
}
