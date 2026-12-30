package com.agy.ui;

import android.Manifest;
import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.ClipData;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.Typeface;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.webkit.PermissionRequest;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebView;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;

import com.agy.bridge.AndroidBridge;
import com.agy.core.CoreRuntimeState;
import com.agy.core.CoreServiceLauncher;
import com.agy.oauth.OAuthManager;
import com.agy.runtime.RuntimeManager;
import com.agy.shell.ShizukuBridge;
import com.agy.theme.ThemeManager;
import com.agy.ui.webview.AgyWebChromeClient;
import com.agy.ui.webview.DesktopModePrefs;
import com.agy.ui.webview.WebViewHost;
import com.agy.voice.NativeVoiceAudioEngine;

import java.util.ArrayList;
import java.util.List;

/**
 * Embedded full-screen Antigravity host inside dsh-Go.
 * Runs the bundled Google {@code language_server} via {@link com.agy.core.CoreServerService}
 * and hosts Antigravity's web UI with {@link NativeVoiceAudioEngine} for true full-duplex
 * 16 kHz / 24 kHz live voice streaming (zero separate STT/TTS models).
 */
public class MainActivity extends Activity
        implements WebViewHost.Listener, AgyWebChromeClient.FileChooserCallback {

    private static final String TAG = "AgyEmbeddedActivity";
    private static final int REQUEST_FILE_CHOOSER = 2102;
    private static final int REQUEST_AUDIO_WEBVIEW = 2103;
    private static final int REQUEST_AUDIO_JS = 2104;
    private static final long POLL_INTERVAL_MS = 120L;
    private static final long SPLASH_TIMEOUT_MS = 60_000L;

    public static volatile MainActivity activeActivity;

    private ThemeManager themeManager;
    private OAuthManager oauthManager;
    private RuntimeManager runtimeManager;
    private AndroidBridge androidBridge;
    private WebViewHost webViewHost;
    private FrameLayout rootLayout;
    private FrameLayout overlayLayout;
    private ProgressBar progressBar;
    private TextView statusTitle;
    private TextView statusDetail;
    private Button retryButton;

    private ValueCallback<Uri[]> filePathCallback;
    private PermissionRequest pendingWebPermissionRequest;
    private String pendingMicJsCallbackId;

    private boolean appLoaded = false;
    private int loadedGeneration = -1;
    private boolean fatalShown = false;
    private long bootDeadline = 0L;

    private final Handler handler = new Handler(Looper.getMainLooper());

    private final Runnable pollCore = new Runnable() {
        @Override
        public void run() {
            if (isFinishing() || isDestroyed()) return;
            watchCore();
            long delay = (appLoaded && CoreRuntimeState.lastError == null) ? 1200L : POLL_INTERVAL_MS;
            handler.postDelayed(this, delay);
        }
    };

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        activeActivity = this;

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            getWindow().setStatusBarColor(Color.parseColor("#101012"));
            getWindow().setNavigationBarColor(Color.parseColor("#101012"));
        }

        themeManager = new ThemeManager(this);
        themeManager.applyToActivity(this);
        oauthManager = new OAuthManager();
        runtimeManager = new RuntimeManager(this);
        ShizukuBridge shizuku = new ShizukuBridge(this);
        androidBridge = new AndroidBridge(this, runtimeManager, shizuku, oauthManager, themeManager);
        androidBridge.setActivity(this);

        rootLayout = new FrameLayout(this);
        rootLayout.setBackgroundColor(themeManager.backgroundColor());
        rootLayout.setFitsSystemWindows(true);

        webViewHost = new WebViewHost(this, themeManager, oauthManager, androidBridge, this);
        webViewHost.setListener(this);
        WebView wv = webViewHost.getWebView();
        wv.setVisibility(View.INVISIBLE);
        rootLayout.addView(wv, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        buildOverlay();
        rootLayout.addView(overlayLayout, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));

        setContentView(rootLayout);

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M
                && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{Manifest.permission.RECORD_AUDIO}, REQUEST_AUDIO_JS);
        }

        startCore();
    }

    private void buildOverlay() {
        overlayLayout = new FrameLayout(this);
        overlayLayout.setBackgroundColor(themeManager.backgroundColor());
        overlayLayout.setClickable(true);

        LinearLayout center = new LinearLayout(this);
        center.setOrientation(LinearLayout.VERTICAL);
        center.setGravity(Gravity.CENTER_HORIZONTAL);
        int pad = dp(24);
        center.setPadding(pad, pad, pad, pad);

        int fg = themeManager.isDark() ? Color.WHITE : Color.parseColor("#111114");
        int muted = themeManager.isDark() ? Color.parseColor("#A1A1AA") : Color.parseColor("#52525B");

        progressBar = new ProgressBar(this);
        center.addView(progressBar, new LinearLayout.LayoutParams(dp(36), dp(36)));

        statusTitle = new TextView(this);
        statusTitle.setText("Starting Antigravity…");
        statusTitle.setTextColor(fg);
        statusTitle.setTextSize(TypedValue.COMPLEX_UNIT_SP, 17);
        statusTitle.setTypeface(Typeface.DEFAULT_BOLD);
        statusTitle.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams titleLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        titleLp.topMargin = dp(18);
        center.addView(statusTitle, titleLp);

        ScrollView detailScroll = new ScrollView(this);
        statusDetail = new TextView(this);
        statusDetail.setText("Unpacking native language server and live voice engine on first launch.");
        statusDetail.setTextColor(muted);
        statusDetail.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        statusDetail.setGravity(Gravity.CENTER);
        detailScroll.addView(statusDetail);
        LinearLayout.LayoutParams detailLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        detailLp.topMargin = dp(10);
        center.addView(detailScroll, detailLp);

        LinearLayout buttons = new LinearLayout(this);
        buttons.setOrientation(LinearLayout.HORIZONTAL);
        buttons.setGravity(Gravity.CENTER);
        LinearLayout.LayoutParams btnRowLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        btnRowLp.topMargin = dp(20);

        retryButton = new Button(this);
        retryButton.setText("Retry");
        retryButton.setVisibility(View.GONE);
        retryButton.setOnClickListener(v -> {
            fatalShown = false;
            retryButton.setVisibility(View.GONE);
            progressBar.setVisibility(View.VISIBLE);
            statusTitle.setText("Restarting Antigravity…");
            statusDetail.setText("Reconnecting to the local language server.");
            startCore();
        });
        buttons.addView(retryButton);

        Button backBtn = new Button(this);
        backBtn.setText("Back to DSH Go");
        backBtn.setOnClickListener(v -> finish());
        LinearLayout.LayoutParams backLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        backLp.leftMargin = dp(12);
        buttons.addView(backBtn, backLp);

        center.addView(buttons, btnRowLp);

        FrameLayout.LayoutParams centerLp = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        centerLp.gravity = Gravity.CENTER;
        overlayLayout.addView(center, centerLp);
    }

    private void startCore() {
        appLoaded = false;
        fatalShown = false;
        bootDeadline = System.currentTimeMillis() + SPLASH_TIMEOUT_MS;
        CoreRuntimeState.uiInForeground = true;
        CoreServiceLauncher.start(this);
        handler.removeCallbacks(pollCore);
        handler.post(pollCore);
    }

    private void watchCore() {
        if (fatalShown) return;

        String err = CoreRuntimeState.lastError;
        if (err != null && !err.isEmpty()) {
            showFatalError(err);
            return;
        }

        if (CoreRuntimeState.installing) {
            statusTitle.setText("Preparing Antigravity…");
            statusDetail.setText("Extracting language server (~260 MB) and web UI. This only happens once.");
            bootDeadline = System.currentTimeMillis() + SPLASH_TIMEOUT_MS;
            return;
        }

        String url = CoreRuntimeState.serverUrl;
        int gen = CoreRuntimeState.readyGeneration;
        if (url != null && !url.isEmpty() && (!appLoaded || loadedGeneration != gen)) {
            appLoaded = true;
            loadedGeneration = gen;
            statusTitle.setText("Loading Antigravity UI…");
            statusDetail.setText("Connecting to local loopback HTTPS + native voice relay.");
            webViewHost.loadApp();
            // Fallback dismiss in case JS ready signal is slow.
            handler.postDelayed(() -> {
                if (!fatalShown && overlayLayout.getVisibility() == View.VISIBLE) {
                    dismissSplash();
                }
            }, 8000L);
            return;
        }

        if (!appLoaded && System.currentTimeMillis() > bootDeadline) {
            showFatalError("Timed out waiting for the local Antigravity language server to start.");
        }
    }

    public void dismissSplash() {
        runOnUiThread(() -> {
            if (isFinishing() || isDestroyed()) return;
            CoreRuntimeState.uiReady = true;
            webViewHost.getWebView().setVisibility(View.VISIBLE);
            overlayLayout.setVisibility(View.GONE);
        });
    }

    public void showFatalError(String message) {
        runOnUiThread(() -> {
            if (isFinishing() || isDestroyed()) return;
            fatalShown = true;
            progressBar.setVisibility(View.GONE);
            retryButton.setVisibility(View.VISIBLE);
            statusTitle.setText("Antigravity failed to start");
            statusDetail.setText(message == null || message.trim().isEmpty() ? "Unknown error" : message);
            overlayLayout.setVisibility(View.VISIBLE);
        });
    }

    public void prepareForCoreRestart() {
        runOnUiThread(() -> {
            appLoaded = false;
            fatalShown = false;
            progressBar.setVisibility(View.VISIBLE);
            retryButton.setVisibility(View.GONE);
            statusTitle.setText("Restarting Antigravity…");
            statusDetail.setText("Reconnecting to the local language server.");
            overlayLayout.setVisibility(View.VISIBLE);
            webViewHost.getWebView().setVisibility(View.INVISIBLE);
            bootDeadline = System.currentTimeMillis() + SPLASH_TIMEOUT_MS;
        });
    }

    public void onCoreStoppedCleanly() {
        runOnUiThread(() -> {
            if (!isFinishing() && !isDestroyed()) {
                finish();
            }
        });
    }

    public void enterCompanionHostMode(String hostname) {
        // Companion Host Mode is not used inside dsh-Go.
    }

    public boolean isDesktopMode() {
        return DesktopModePrefs.isDesktopMode(this);
    }

    public void setDesktopMode(boolean enabled) {
        DesktopModePrefs.setDesktopMode(this, enabled);
        if (webViewHost != null) {
            webViewHost.setDesktopMode(enabled);
        }
    }

    public void requestWebViewAudioPermission(PermissionRequest request) {
        runOnUiThread(() -> {
            if (pendingWebPermissionRequest != null) {
                try {
                    pendingWebPermissionRequest.deny();
                } catch (Throwable ignored) {}
            }
            pendingWebPermissionRequest = request;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M
                    && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                requestPermissions(new String[]{Manifest.permission.RECORD_AUDIO}, REQUEST_AUDIO_WEBVIEW);
            } else {
                grantPendingWebPermission();
            }
        });
    }

    public void requestMicAccessFromJs(String callbackId) {
        runOnUiThread(() -> {
            pendingMicJsCallbackId = callbackId;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M
                    && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                requestPermissions(new String[]{Manifest.permission.RECORD_AUDIO}, REQUEST_AUDIO_JS);
            } else {
                resolveJsMicCallback("granted");
            }
        });
    }

    private void grantPendingWebPermission() {
        PermissionRequest req = pendingWebPermissionRequest;
        pendingWebPermissionRequest = null;
        if (req == null) return;
        try {
            List<String> allowed = new ArrayList<>();
            for (String r : req.getResources()) {
                if (PermissionRequest.RESOURCE_AUDIO_CAPTURE.equals(r)
                        || PermissionRequest.RESOURCE_VIDEO_CAPTURE.equals(r)) {
                    allowed.add(r);
                }
            }
            if (!allowed.isEmpty()) {
                req.grant(allowed.toArray(new String[0]));
            } else {
                req.deny();
            }
        } catch (Throwable t) {
            Log.w(TAG, "grantPendingWebPermission failed: " + t.getMessage());
        }
    }

    private void resolveJsMicCallback(String status) {
        String id = pendingMicJsCallbackId;
        pendingMicJsCallbackId = null;
        if (id == null || webViewHost == null) return;
        String safeId = id.replace("'", "");
        webViewHost.getWebView().evaluateJavascript(
                "window.__agResolveMicAccess&&window.__agResolveMicAccess('" + safeId + "','" + status + "');",
                null);
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        boolean granted = grantResults != null && grantResults.length > 0
                && grantResults[0] == PackageManager.PERMISSION_GRANTED;
        if (requestCode == REQUEST_AUDIO_WEBVIEW) {
            if (granted) {
                grantPendingWebPermission();
            } else if (pendingWebPermissionRequest != null) {
                try { pendingWebPermissionRequest.deny(); } catch (Throwable ignored) {}
                pendingWebPermissionRequest = null;
            }
        } else if (requestCode == REQUEST_AUDIO_JS) {
            resolveJsMicCallback(granted ? "granted" : "denied");
        }
    }

    @Override
    public boolean onShowFileChooser(WebView webView,
                                     ValueCallback<Uri[]> callback,
                                     WebChromeClient.FileChooserParams params) {
        if (filePathCallback != null) {
            filePathCallback.onReceiveValue(null);
            filePathCallback = null;
        }
        filePathCallback = callback;
        try {
            Intent intent = params.createIntent();
            intent.addCategory(Intent.CATEGORY_OPENABLE);
            startActivityForResult(intent, REQUEST_FILE_CHOOSER);
            return true;
        } catch (ActivityNotFoundException e) {
            filePathCallback = null;
            return false;
        }
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        super.onActivityResult(requestCode, resultCode, data);
        if (requestCode == REQUEST_FILE_CHOOSER && filePathCallback != null) {
            Uri[] results = null;
            if (resultCode == Activity.RESULT_OK && data != null) {
                if (data.getClipData() != null) {
                    ClipData clip = data.getClipData();
                    results = new Uri[clip.getItemCount()];
                    for (int i = 0; i < clip.getItemCount(); i++) {
                        results[i] = clip.getItemAt(i).getUri();
                    }
                } else if (data.getData() != null) {
                    results = new Uri[]{data.getData()};
                }
            }
            filePathCallback.onReceiveValue(results);
            filePathCallback = null;
        }
    }

    @Override
    public void onPageFinished(String url) {
        // Keep splash visible until JS calls onUiReady() or fallback timer fires.
    }

    @Override
    protected void onResume() {
        super.onResume();
        activeActivity = this;
        CoreRuntimeState.uiInForeground = true;
        if (webViewHost != null) {
            webViewHost.getWebView().onResume();
            webViewHost.getWebView().evaluateJavascript(
                    "window.dispatchEvent(new Event('agy:host-resume'));", null);
        }
    }

    @Override
    protected void onPause() {
        CoreRuntimeState.uiInForeground = false;
        if (webViewHost != null) {
            webViewHost.getWebView().onPause();
        }
        super.onPause();
    }

    @Override
    public void onBackPressed() {
        if (webViewHost != null && webViewHost.getWebView().canGoBack()) {
            webViewHost.getWebView().goBack();
            return;
        }
        super.onBackPressed();
    }

    @Override
    protected void onDestroy() {
        handler.removeCallbacks(pollCore);
        try {
            NativeVoiceAudioEngine.getInstance(this).stopAll();
        } catch (Throwable ignored) {}
        if (pendingWebPermissionRequest != null) {
            try { pendingWebPermissionRequest.deny(); } catch (Throwable ignored) {}
            pendingWebPermissionRequest = null;
        }
        if (androidBridge != null) {
            androidBridge.setActivity(null);
        }
        if (webViewHost != null) {
            try {
                webViewHost.freeMemory();
                webViewHost.getWebView().destroy();
            } catch (Throwable ignored) {}
        }
        if (activeActivity == this) {
            activeActivity = null;
        }
        super.onDestroy();
    }

    private int dp(int value) {
        return Math.round(TypedValue.applyDimension(
                TypedValue.COMPLEX_UNIT_DIP, value, getResources().getDisplayMetrics()));
    }
}
