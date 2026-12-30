package com.agy.ui.download;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.webkit.WebView;

public final class FileDownloader {
    private FileDownloader() {}
    public static void handleDownload(Activity activity, WebView webView, String url,
                                      String userAgent, String contentDisposition,
                                      String mimetype, long contentLength) {
        if (activity == null || url == null || (!url.startsWith("http://") && !url.startsWith("https://"))) {
            return;
        }
        try {
            Intent i = new Intent(Intent.ACTION_VIEW, Uri.parse(url));
            i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            activity.startActivity(i);
        } catch (Throwable ignored) {}
    }
    public static void handleBlobData(Activity activity, String base64, String filename, String mimeType) {}
}
