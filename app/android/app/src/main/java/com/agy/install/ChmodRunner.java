package com.agy.install;

import android.system.Os;
import java.io.File;

public final class ChmodRunner {
    private ChmodRunner() {}
    public static void rawChmod(File file, String octal) {
        if (file == null || octal == null) return;
        try {
            Os.chmod(file.getAbsolutePath(), Integer.parseInt(octal, 8));
        } catch (Throwable ignored) {}
    }
}
