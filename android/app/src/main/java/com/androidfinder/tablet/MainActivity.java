package com.androidfinder.tablet;

import android.animation.ValueAnimator;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.hardware.usb.UsbAccessory;
import android.hardware.usb.UsbManager;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.ParcelFileDescriptor;
import android.os.SystemClock;
import android.util.Log;
import android.view.Display;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.Window;
import android.view.WindowManager;
import android.widget.TextView;

import androidx.activity.OnBackPressedCallback;
import androidx.appcompat.app.AppCompatActivity;
import androidx.core.graphics.Insets;
import androidx.core.view.ViewCompat;
import androidx.core.view.WindowCompat;
import androidx.core.view.WindowInsetsCompat;
import androidx.core.view.WindowInsetsControllerCompat;

import com.google.android.material.bottomsheet.BottomSheetBehavior;
import com.google.android.material.bottomsheet.BottomSheetDialog;
import com.google.android.material.dialog.MaterialAlertDialogBuilder;
import com.google.android.material.materialswitch.MaterialSwitch;
import com.google.android.material.progressindicator.CircularProgressIndicator;
import com.google.android.material.progressindicator.LinearProgressIndicator;

import org.json.JSONException;
import org.json.JSONObject;

import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.NetworkInterface;
import java.net.Socket;
import java.text.DateFormat;
import java.util.Collections;
import java.util.Date;
import java.util.List;
import java.util.Locale;

public final class MainActivity extends AppCompatActivity implements Server.Handler, Session.Listener,
        AccessoryChannel.Host,
        VideoDecoder.Sink, SurfaceHolder.Callback, Benchmark.Host, GlRenderer.Callback {
    private static final String TAG = "AndroidFinder";
    private static final String REASON_BACKGROUND = "The tablet app went to the background";
    private static final String REASON_USER = "You disconnected";

    private final Handler ui = new Handler(Looper.getMainLooper());

    private Settings settings;
    /** Codec id → decoder this device would use, only for decodable codecs. */
    private java.util.Map<String, VideoDecoder.Choice> decoders;
    /** Codec id → decoder candidates, best first (DecoderProbe tries the first two). */
    private java.util.Map<String, java.util.List<VideoDecoder.Choice>> candidates;
    private String probeKey;
    private boolean probing;
    /** Incremented whenever a host session starts (any thread reads it via the probe watch). */
    private volatile long sessionEpoch;
    /** The probe results in use are provisional (measured during a stream): re-run when idle. */
    private boolean idleProbePending;
    private SettingsPanel sheetSettings;
    private android.widget.TableLayout decoderTable;
    private TextView probeStatus;
    private View recheckButton;
    private VideoDecoder decoder;
    private Server server;
    private volatile Session session;

    // UI-thread state.
    private boolean listenEnabled = true;
    private boolean listening;
    private boolean streaming;
    private String hostName;
    private int streamWidth, streamHeight, streamFps;
    private String streamCodec, hostEncoder;  // from STREAM_START
    private String benchCodec;                 // codec of the running capability check
    private String lastReason;
    private boolean glFailedThisSession;
    private GlRenderer glRenderer;
    private volatile Benchmark benchmark;
    private volatile JSONObject hostStats;
    private final AudioPlayer audio = new AudioPlayer();
    private String tabletInfo = "…";
    private DeviceIdentity identity;
    /** A banner (e.g. a NOTICE) that arrived while connected but before the stream view is up. */
    private String pendingBanner;
    /** elapsedRealtime of the last frame / cursor move here / local input (any thread). */
    private volatile long lastActivityMs;
    /** The window is dimmed for idleness (written on the UI thread). */
    private volatile boolean dimmed;
    private ValueAnimator dimFade;

    private View home;
    private StreamLayout stream;
    private SurfaceView surfaceView;
    private final CursorLayer cursor = new CursorLayer();
    private InkLayer ink;
    private TextView statsView, bannerView, stateView, detailView, wifiText, addressesView;
    private TextView usbNoteView, linkHint;
    private com.google.android.material.button.MaterialButtonToggleGroup linkGroup;
    private View wifiSection, usbSection;
    /** settings.link for other threads (the accept and accessory threads decide with it). */
    private volatile String linkMode;

    private static final String ACTION_USB_PERMISSION = BuildConfig.APPLICATION_ID + ".USB_PERMISSION";
    private UsbManager usb;
    /** Between onStart and onStop: only then may a session start. */
    private boolean started;
    /** Permission was requested for the attached accessory (reset on detach): never nag twice. */
    private boolean accessoryPermissionAsked;
    private volatile boolean accessoryOpenFailed;
    /** UsbManager.ACTION_USB_STATE (hidden, sticky): extras connected / configured / per function. */
    private static final String ACTION_USB_STATE = "android.hardware.usb.action.USB_STATE";
    /** The opened accessory (UI thread), kept open while attached and accepting connections. */
    private volatile AccessoryChannel accessory;
    /**
     * The USB port is in accessory mode with a host configured (USB_STATE), or the system just
     * launched us for an attached accessory. getAccessoryList() goes stale after the USB
     * functions change without a DETACHED, and holding /dev/usb_accessory then stops the system
     * from switching the next host into accessory mode: open only while this is true.
     */
    private volatile boolean accessoryMode;
    private final Runnable accessoryRetry = this::tryAccessory;
    private final BroadcastReceiver usbReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            String action = intent.getAction();
            if (ACTION_USB_STATE.equals(action)) {
                boolean active = usbStateAccessory(intent);
                if (active == accessoryMode) return;
                accessoryMode = active;
                Log.i(TAG, "USB accessory mode " + (active ? "on" : "off"));
                if (active) {
                    tryAccessory();
                } else {
                    Session s = session;
                    if (s != null && s.link.isAccessory()) s.close("The USB connection ended", false);
                    closeAccessory();
                }
            } else if (UsbManager.ACTION_USB_ACCESSORY_DETACHED.equals(action)) {
                accessoryMode = false;
                Log.i(TAG, "USB accessory detached");
                accessoryPermissionAsked = false;
                ui.removeCallbacks(accessoryRetry);
                Session s = session;
                if (s != null && s.link.isAccessory()) s.close("The USB cable was unplugged", false);
                closeAccessory();
            } else if (ACTION_USB_PERMISSION.equals(action)) {
                UsbAccessory acc = Accessory.find(usb);
                if (acc != null && !usb.hasPermission(acc)) {
                    lastReason = getString(R.string.usb_permission_denied);
                    updateHome();
                } else {
                    tryAccessory();
                }
            }
        }
    };
    private CircularProgressIndicator progress;
    private MaterialSwitch listenSwitch;
    private SettingsPanel homeSettings;
    private InputHandler input;
    private BottomSheetDialog sheet;
    private OnBackPressedCallback backCallback;
    private View benchOverlay, checkButton, resultsButton;
    private TextView benchCombo, benchSummary, tabletInfoView;
    private LinearProgressIndicator benchProgress;

    private NsdManager nsd;
    private NsdManager.RegistrationListener nsdListener;
    private ConnectivityManager connectivity;
    private final ConnectivityManager.NetworkCallback networkCallback = new ConnectivityManager.NetworkCallback() {
        @Override public void onAvailable(Network network) { ui.post(MainActivity.this::refreshAddresses); }
        @Override public void onLost(Network network) { ui.post(MainActivity.this::refreshAddresses); }
    };

    // ------------------------------------------------------------------ lifecycle

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        Window window = getWindow();
        WindowCompat.setDecorFitsSystemWindows(window, false);
        // Awake whenever the app is on screen, streaming or waiting for the Mac (the flag only holds
        // while this window is visible: in the background the tablet sleeps as usual).
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        if (Build.VERSION.SDK_INT >= 30) {
            // The Tab S8 Ultra's notch sits on a long edge; "always" lets the video use the full panel.
            WindowManager.LayoutParams lp = window.getAttributes();
            lp.layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS;
            window.setAttributes(lp);
        }
        setContentView(R.layout.activity_main);

        candidates = VideoDecoder.candidates();
        settings = new Settings(this);
        identity = new DeviceIdentity(this);
        probeKey = DecoderProbe.cacheKey(candidates);
        long t0 = android.os.SystemClock.elapsedRealtime();
        DecoderProbe.Report cached = DecoderProbe.loadCached(probePrefs(), probeKey);
        if (cached != null) {
            Log.i(TAG, "decoder probe: cached results in " + (android.os.SystemClock.elapsedRealtime() - t0)
                    + " ms (measured " + cached.elapsedMs + " ms)");
            decoders = decodersFrom(cached);
        } else {
            decoders = VideoDecoder.firstCandidates(candidates); // flag-based until measured
        }
        settings.setDecoders(decoders, cached);
        if (!candidates.isEmpty()) decoder = new VideoDecoder(decoders, this);
        server = new Server(this);
        nsd = (NsdManager) getSystemService(Context.NSD_SERVICE);
        connectivity = (ConnectivityManager) getSystemService(Context.CONNECTIVITY_SERVICE);

        home = findViewById(R.id.home);
        stream = findViewById(R.id.stream);
        surfaceView = findViewById(R.id.video_surface);
        stream.setCursorLayer(cursor);
        ink = new InkLayer(getResources().getDisplayMetrics().density);
        ink.setEnabled(settings.inkPreview);
        stream.setInkLayer(ink);
        statsView = findViewById(R.id.stats);
        bannerView = findViewById(R.id.banner);
        stateView = findViewById(R.id.state);
        detailView = findViewById(R.id.detail);
        wifiText = findViewById(R.id.wifi_text);
        addressesView = findViewById(R.id.addresses);
        usbNoteView = findViewById(R.id.usb_note);
        linkHint = findViewById(R.id.link_hint);
        linkGroup = findViewById(R.id.link_group);
        wifiSection = findViewById(R.id.wifi_section);
        usbSection = findViewById(R.id.usb_section);
        linkMode = settings.link;
        linkGroup.check(linkButton(settings.link));
        bindLink();
        linkGroup.addOnButtonCheckedListener((g, id, checked) -> {
            if (!checked) return;
            for (String m : LinkPolicy.MODES) if (linkButton(m) == id) setLink(m);
        });
        progress = findViewById(R.id.progress);
        listenSwitch = findViewById(R.id.listen_switch);
        benchOverlay = findViewById(R.id.bench_overlay);
        benchCombo = findViewById(R.id.bench_combo);
        benchProgress = findViewById(R.id.bench_progress);
        benchSummary = findViewById(R.id.bench_summary);
        tabletInfoView = findViewById(R.id.tablet_info);
        decoderTable = findViewById(R.id.decoder_table);
        probeStatus = findViewById(R.id.probe_status);
        recheckButton = findViewById(R.id.recheck_button);
        recheckButton.setOnClickListener(v -> startProbe());
        checkButton = findViewById(R.id.check_button);
        resultsButton = findViewById(R.id.results_button);
        checkButton.setOnClickListener(v -> startBenchmark());
        resultsButton.setOnClickListener(v -> showResultsDialog(settings.benchResults, false, settings.codec));
        findViewById(R.id.bench_cancel).setOnClickListener(v -> {
            Benchmark b = benchmark;
            if (b != null) b.cancel();
        });
        tabletInfoView.setText(tabletInfo);
        refreshTabletInfo();

        wifiText.setText(getString(R.string.wifi_text, Protocol.PORT));
        homeSettings = new SettingsPanel(findViewById(R.id.home_settings), settings, this::onSettingsChanged);
        updateDecoderTable();
        // Not cached yet: measure once launch has settled (a probe racing app start-up read AV1
        // at ~160-230 fps vs ~350 idle). If the Mac connects meanwhile the run is provisional
        // and repeated when idle; the UI uses the decoders' own claims until then.
        if (cached == null && !candidates.isEmpty()) ui.postDelayed(this::startProbe, IDLE_PROBE_DELAY_MS);

        ViewCompat.setOnApplyWindowInsetsListener(home, (v, insets) -> {
            Insets bars = insets.getInsets(WindowInsetsCompat.Type.systemBars()
                    | WindowInsetsCompat.Type.displayCutout());
            v.setPadding(bars.left, bars.top, bars.right, bars.bottom);
            return WindowInsetsCompat.CONSUMED;
        });

        listenSwitch.setChecked(true);
        listenSwitch.setOnCheckedChangeListener((b, checked) -> {
            listenEnabled = checked;
            if (checked) {
                lastReason = null;
                startListening();
                tryAccessory();
            } else {
                stopListening();
            }
            updateHome();
        });

        surfaceView.getHolder().addCallback(this);
        input = new InputHandler(stream, this::send, ink);
        stream.setInputHandler(input);

        backCallback = new OnBackPressedCallback(false) {
            @Override
            public void handleOnBackPressed() {
                Benchmark b = benchmark;
                if (b != null) b.cancel(); else showStreamSheet();
            }
        };
        getOnBackPressedDispatcher().addCallback(this, backCallback);

        if (candidates.isEmpty()) lastReason = "This tablet has no AV1, HEVC or H.264 video decoder.";
        usb = (UsbManager) getSystemService(Context.USB_SERVICE);
        IntentFilter usbFilter = new IntentFilter(UsbManager.ACTION_USB_ACCESSORY_DETACHED);
        usbFilter.addAction(ACTION_USB_PERMISSION);
        usbFilter.addAction(ACTION_USB_STATE); // sticky: delivers the current state right away
        accessoryMode = UsbManager.ACTION_USB_ACCESSORY_ATTACHED.equals(getIntent().getAction());
        Intent usbState = androidx.core.content.ContextCompat.registerReceiver(this, usbReceiver, usbFilter,
                androidx.core.content.ContextCompat.RECEIVER_NOT_EXPORTED);
        // Known before the first connection can arrive, so Automatic does not let Wi-Fi in while
        // the Mac is on the cable (the receiver sees the same sticky state and keeps it).
        if (usbState != null && ACTION_USB_STATE.equals(usbState.getAction()) && usbStateAccessory(usbState)) {
            accessoryMode = true;
        }
        updateHome();
    }

    @Override
    protected void onStart() {
        super.onStart();
        started = true;
        refreshAddresses();
        try {
            connectivity.registerDefaultNetworkCallback(networkCallback);
        } catch (RuntimeException e) {
            Log.w(TAG, "network callback", e);
        }
        tryAccessory(); // before listening: Automatic refuses Wi-Fi once the cable is in use
        if (listenEnabled && decoder != null) startListening();
        updateHome();
    }

    @Override
    protected void onResume() {
        super.onResume();
        refreshUsbSetup();
        tryAccessory();
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        if (UsbManager.ACTION_USB_ACCESSORY_ATTACHED.equals(intent.getAction())) {
            accessoryMode = true;
            tryAccessory();
        }
    }

    @Override
    protected void onStop() {
        super.onStop();
        started = false;
        ui.removeCallbacks(accessoryRetry);
        try {
            connectivity.unregisterNetworkCallback(networkCallback);
        } catch (RuntimeException ignored) {
        }
        Session s = session;
        if (s != null) s.close(REASON_BACKGROUND); // first: its BYE goes out before the accessory closes
        audio.release();
        stopListening();
    }

    @Override
    protected void onDestroy() {
        super.onDestroy();
        unregisterReceiver(usbReceiver);
        Session s = session;
        if (s != null) s.close(REASON_BACKGROUND);
        stopListening();
        if (decoder != null) decoder.shutdown();
        cursor.release();
        ink.release();
        ui.removeCallbacksAndMessages(null);
    }

    private void startListening() {
        if (listening) return;
        listening = true;
        server.start();
        if (LinkPolicy.advertises(settings.link)) registerNsd();
    }

    private void stopListening() {
        closeAccessory();
        if (!listening) return;
        listening = false;
        server.stop();
        unregisterNsd();
    }

    private void registerNsd() {
        if (nsdListener != null) return;
        NsdServiceInfo info = new NsdServiceInfo();
        info.setServiceName(identity.name); // NSD appends " (2)" etc. on a name clash
        info.setAttribute("id", identity.id);
        info.setServiceType("_androidfinder._tcp");
        info.setPort(Protocol.PORT);
        nsdListener = new NsdManager.RegistrationListener() {
            @Override public void onRegistrationFailed(NsdServiceInfo i, int err) { Log.w(TAG, "NSD register failed " + err); }
            @Override public void onUnregistrationFailed(NsdServiceInfo i, int err) { Log.w(TAG, "NSD unregister failed " + err); }
            @Override public void onServiceRegistered(NsdServiceInfo i) { Log.i(TAG, "NSD registered " + i.getServiceName()); }
            @Override public void onServiceUnregistered(NsdServiceInfo i) { Log.i(TAG, "NSD unregistered"); }
        };
        try {
            nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, nsdListener);
        } catch (RuntimeException e) {
            Log.w(TAG, "NSD register", e);
            nsdListener = null;
        }
    }

    private void unregisterNsd() {
        if (nsdListener == null) return;
        try {
            nsd.unregisterService(nsdListener);
        } catch (RuntimeException e) {
            Log.w(TAG, "NSD unregister", e);
        }
        nsdListener = null;
    }

    // ------------------------------------------------------------------ connection (other threads)

    @Override
    public boolean onAccept(Socket socket) {
        Link link;
        try {
            link = Link.tcp(socket);
        } catch (Exception e) {
            Log.w(TAG, "session setup", e);
            return false;
        }
        Session s = admit(link);
        if (s == null) return false;
        Log.i(TAG, "host connected over " + s.link.kind + " from " + s.link.address);
        startSession(s, true);
        return true;
    }

    /**
     * Any thread: one session at a time, over the links "Connect over" allows (LinkPolicy). A
     * connection that preempts the running session ends it first (BYE / TCP close); null refuses.
     */
    private Session admit(Link link) {
        String mode = linkMode;
        boolean cable = cablePresent();
        if (!LinkPolicy.allowed(mode, link.kind, cable)) {
            if (!link.isAccessory()) Log.i(TAG, "refused " + link.kind + " connection (connect over " + mode + ")");
            return null;
        }
        synchronized (this) {
            Session active = session;
            if (active != null) {
                if (!LinkPolicy.preempts(mode, link.kind, active.link.kind, cable)) return null;
                Log.i(TAG, link.kind + " connection replaces the " + active.link.kind + " session");
                // onClosed (same thread) clears the session and resets the stream first.
                active.close(LinkPolicy.isUsb(link.kind) ? LinkPolicy.REASON_TO_USB : LinkPolicy.REASON_TO_WIFI);
            }
            Session s = new Session(link, this);
            session = s;
            sessionEpoch++;
            return s;
        }
    }

    /**
     * Any thread: a Mac is usable on the cable — the accessory is open, or the port is in
     * accessory mode with permission and the open is due (not while it keeps failing).
     */
    private boolean cablePresent() {
        if (accessory != null) return true;
        if (!accessoryMode || accessoryOpenFailed) return false;
        UsbAccessory acc = Accessory.find(usb);
        return acc != null && usb.hasPermission(acc);
    }

    private static boolean usbStateAccessory(Intent intent) {
        return Accessory.modeActive(intent.getBooleanExtra("connected", false),
                intent.getBooleanExtra("configured", false),
                intent.getBooleanExtra("accessory", false)); // UsbManager.USB_FUNCTION_ACCESSORY (hidden)
    }

    private void startSession(Session s, boolean readerThread) {
        s.start(Protocol.json(Protocol.HELLO, helloJson().toString()), readerThread);
        ui.post(() -> {
            glFailedThisSession = false;
            updateHome();
        });
    }

    /**
     * UI thread: open the Mac's USB accessory if it is attached (asking for permission once).
     * Runs on resume, on the ATTACHED intent, on permission, and whenever a session ends.
     * The accessory then stays open; sessions come and go on it ({@link AccessoryChannel}).
     */
    private void tryAccessory() {
        ui.removeCallbacks(accessoryRetry);
        if (!started || !listenEnabled || decoder == null || accessory != null || !accessoryMode
                || !LinkPolicy.opensAccessory(settings.link)) return;
        UsbAccessory acc = Accessory.find(usb);
        if (acc == null) return;
        if (!usb.hasPermission(acc)) {
            if (!accessoryPermissionAsked) {
                accessoryPermissionAsked = true;
                Log.i(TAG, "requesting USB accessory permission");
                Intent i = new Intent(ACTION_USB_PERMISSION).setPackage(getPackageName());
                usb.requestPermission(acc, PendingIntent.getBroadcast(this, 0, i, PendingIntent.FLAG_IMMUTABLE));
            }
            return;
        }
        ParcelFileDescriptor pfd = null;
        try {
            pfd = usb.openAccessory(acc);
        } catch (RuntimeException e) {
            if (!accessoryOpenFailed) Log.w(TAG, "openAccessory", e);
        }
        if (pfd == null) {
            // A read left pending in the kernel by an earlier open holds the device until the
            // Mac's next transfer, and the open fails while no host uses the accessory.
            if (!accessoryOpenFailed) Log.w(TAG, "openAccessory failed; retrying every second");
            accessoryOpenFailed = true;
            ui.postDelayed(accessoryRetry, 1000);
            return;
        }
        if (accessoryOpenFailed) Log.i(TAG, "openAccessory succeeded");
        accessoryOpenFailed = false;
        accessory = new AccessoryChannel(pfd, this);
        accessory.start();
        Log.i(TAG, "USB accessory open; waiting for the Mac");
    }

    private void closeAccessory() {
        ui.removeCallbacks(accessoryRetry);
        AccessoryChannel c = accessory;
        accessory = null;
        if (c != null) c.close("USB accessory closed");
    }

    @Override
    public Session onAccessoryConnection(AccessoryChannel channel, Link link) {
        Session s = admit(link); // refused: the accessory stays open and the Mac keeps pinging
        if (s == null) return null;
        Log.i(TAG, "host connected over USB accessory");
        startSession(s, false);
        return s;
    }

    @Override
    public void onAccessoryLost(AccessoryChannel channel, String reason) {
        ui.post(() -> {
            if (accessory != channel) return;
            accessory = null;
            accessoryMode = false; // reopen only after a fresh attach (USB_STATE / ATTACHED)
        });
    }

    @Override
    public void onListenError(String message) {
        ui.post(() -> {
            lastReason = message;
            updateHome();
        });
    }

    private JSONObject helloJson() {
        JSONObject j = streamSettingsJson();
        try {
            j.put("app", "AndroidFinder");
            j.put("appVersion", BuildConfig.VERSION_NAME);
            j.put("device", Build.MODEL);
            j.put("deviceId", identity.id);
            j.put("audio", settings.sound);
            j.put("deviceName", identity.name);
            j.put("panelWidth", settings.panelWidth);
            j.put("panelHeight", settings.panelHeight);
            org.json.JSONArray rates = new org.json.JSONArray();
            for (int r : settings.panelRefresh) rates.put(r);
            j.put("panelRefresh", rates);
            VideoDecoder.Choice chosen = decoders.get(settings.codec);
            j.put("decoder", chosen.name);
            j.put("hardwareDecoder", chosen.hardware);
            JSONObject all = new JSONObject();
            for (VideoDecoder.Choice c : decoders.values()) {
                all.put(c.codec, new JSONObject().put("name", c.name).put("hardware", c.hardware));
            }
            j.put("decoders", all);
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
        return j;
    }

    private JSONObject streamSettingsJson() {
        JSONObject j = new JSONObject();
        try {
            j.put("proto", Protocol.VERSION);
            j.put("width", settings.width);
            j.put("height", settings.height);
            j.put("fps", settings.fps);
            j.put("quality", settings.quality);
            j.put("codec", settings.codec);
            j.put("benchmark", false);
        } catch (JSONException e) {
            throw new IllegalStateException(e);
        }
        return j;
    }

    private void send(byte[] message) {
        Session s = session;
        if (s != null) s.send(message);
    }

    @Override
    public void onStreamStart(Session s, JSONObject json) {
        if (s != session) return;
        int w = json.optInt("width"), h = json.optInt("height"), fps = json.optInt("fps", 60);
        String host = json.optString("host", "your Mac");
        String codecId = Codecs.fromStreamCodec(json.optString("codec", "av01"));
        String encoder = json.optString("encoder", "");
        Log.i(TAG, "STREAM_START " + json);
        if (w <= 0 || h <= 0) {
            s.close("Invalid STREAM_START from the Mac");
            return;
        }
        // Posted on the codec thread before any following VIDEO frame.
        decoder.configure(w, h, fps, codecId);
        Benchmark b = benchmark;
        if (b != null) b.recordStreamStart(w, h, fps);
        ui.post(() -> {
            if (s != session) return;
            streamCodec = codecId;
            hostEncoder = encoder;
            enterStream(w, h, fps, host);
        });
    }

    @Override
    public void onHostStats(Session s, JSONObject json) {
        if (s != session) return;
        hostStats = json;
        Benchmark b = benchmark;
        if (b != null) b.recordHostStats(json);
    }

    @Override
    public void onVideo(Session s, int seq, boolean keyframe, byte[] data) {
        if (s != session) return;
        Benchmark b = benchmark;
        if (b != null) b.recordVideo();
        decoder.submit(seq, keyframe, data);
    }

    @Override
    public void onCursorPos(Session s, int x, int y, boolean visible) {
        if (s == session && cursor.setPosition(x, y, visible)) noteActivity();
    }

    @Override
    public void onCursorShape(Session s, int w, int h, int hotX, int hotY, byte[] rgba) {
        if (s == session) cursor.setShape(w, h, hotX, hotY, rgba);
    }

    @Override
    public void onAudioStart(Session s, int rate, int channels) {
        if (s == session && settings.sound) audio.start(rate, channels);
    }

    @Override
    public void onAudio(Session s, byte[] pcm, int len) {
        if (s == session) audio.write(pcm, len);
    }

    @Override
    public void onAudioStop(Session s) {
        if (s == session) audio.release();
    }

    @Override
    public void onNotice(Session s, String level, String text) {
        // Every level is user-facing (info carries hints like the Mac-on-battery codec advice).
        if (s == session && !text.isEmpty()) ui.post(() -> showBanner(text));
    }

    @Override
    public void onClosed(Session s, String reason) {
        synchronized (this) {
            if (session != s) return;
            session = null;
        }
        if (decoder != null) decoder.reset();
        audio.release();
        hostStats = null;
        ui.post(() -> {
            Benchmark b = benchmark;
            if (b != null) b.cancel();
            leaveStream();
            pendingBanner = null;
            lastReason = REASON_BACKGROUND.equals(reason) ? null : reason;
            scheduleIdleProbe();
            updateHome();
            tryAccessory(); // the accessory may still be attached (Mac restarting the stream)
        });
    }

    // VideoDecoder.Sink (codec thread)

    @Override
    public void onFrameDone(int seq, int decodeMicros) {
        if (decodeMicros > 0) noteActivity(); // rendered, not dropped
        send(Protocol.frameDone(seq, decodeMicros));
        Benchmark b = benchmark;
        if (b != null) b.recordFrameDone(decodeMicros);
    }

    @Override
    public void onKeyframeNeeded() {
        send(Protocol.empty(Protocol.KEYFRAME_REQUEST));
    }

    @Override
    public void onDecodeServiceTime(int micros) {
        Benchmark b = benchmark;
        if (b != null) b.recordDecodeService(micros);
    }

    @Override
    public void onDecoderError(String message) {
        ui.post(() -> showBanner(message));
    }

    // ------------------------------------------------------------------ surface

    @Override
    public void surfaceCreated(SurfaceHolder holder) {
        applyFrameRate();
        cursor.attach(surfaceView.getSurfaceControl());
        ink.attach(surfaceView.getSurfaceControl());
        attachOutput(holder.getSurface());
    }

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
    }

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        cursor.detach();
        ink.detach();
        detachOutput();
    }

    /** Decoder → SurfaceView directly, or through the GPU sharpening renderer when enabled. */
    private void attachOutput(Surface surface) {
        if (decoder == null) return;
        if (settings.gpuSharpen && !glFailedThisSession && streamWidth > 0) {
            glRenderer = GlRenderer.create(surface, streamWidth, streamHeight, decoder, this);
            if (glRenderer != null) {
                decoder.setOutput(glRenderer.inputSurface(), glRenderer);
                return;
            }
            glFailedThisSession = true;
            showBanner("GPU sharpening is unavailable on this tablet; showing the decoder output directly");
        }
        decoder.setOutput(surface, null);
    }

    private void detachOutput() {
        if (decoder != null) decoder.setOutput(null, null);
        if (glRenderer != null) {
            glRenderer.release();
            glRenderer = null;
        }
    }

    /** Re-plumb the output after the GPU setting changed or the GL path failed. */
    private void reattachOutput() {
        SurfaceHolder holder = surfaceView.getHolder();
        Surface surface = holder.getSurface();
        if (!streaming || surface == null || !surface.isValid()) return;
        detachOutput();
        attachOutput(surface);
    }

    @Override
    public void onGlFailed(String why) {
        ui.post(() -> {
            if (glFailedThisSession) return;
            glFailedThisSession = true;
            showBanner(why + " — showing the decoder output directly");
            reattachOutput();
        });
    }

    // ------------------------------------------------------------------ stream view

    private void enterStream(int w, int h, int fps, String host) {
        streamWidth = w;
        streamHeight = h;
        streamFps = fps;
        hostName = host;
        stream.setStreamSize(w, h);
        if (glRenderer != null) glRenderer.setStreamSize(w, h);
        if (!streaming) {
            streaming = true;
            backCallback.setEnabled(true);
            stream.setVisibility(View.VISIBLE);
            // SurfaceView only tracks its own visibility: toggle it so the surface (and with
            // it the decoder / GL output) is really created and destroyed with the stream view.
            surfaceView.setVisibility(View.VISIBLE);
            home.setVisibility(View.GONE);
            noteActivity();
            ui.removeCallbacks(idleTick);
            ui.postDelayed(idleTick, IdleDim.CHECK_INTERVAL_MS);
            WindowInsetsControllerCompat c = WindowCompat.getInsetsController(getWindow(), getWindow().getDecorView());
            c.setSystemBarsBehavior(WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
            c.hide(WindowInsetsCompat.Type.systemBars());
        }
        applyFrameRate();
        updateSheetTitle();
        decoder.renderedFrames.set(0);
        decoder.decodeMicrosTotal.set(0);
        updateStatsVisibility();
        if (pendingBanner != null) {
            showBanner(pendingBanner);
            pendingBanner = null;
        }
    }

    private void leaveStream() {
        if (!streaming) return;
        streaming = false;
        backCallback.setEnabled(false);
        if (sheet != null) sheet.dismiss();
        input.cancel();
        cursor.reset();
        ink.reset();
        surfaceView.setVisibility(View.GONE);
        stream.setVisibility(View.GONE);
        home.setVisibility(View.VISIBLE);
        bannerView.setVisibility(View.GONE);
        ui.removeCallbacks(idleTick);
        setDimmed(false);
        WindowCompat.getInsetsController(getWindow(), getWindow().getDecorView())
                .show(WindowInsetsCompat.Type.systemBars());
        WindowManager.LayoutParams lp = getWindow().getAttributes();
        lp.preferredDisplayModeId = 0;
        getWindow().setAttributes(lp);
        updateStatsVisibility();
        homeSettings.refresh();
    }

    /** Ask for a display mode whose refresh rate is a multiple of the stream fps (120 Hz for 120 fps). */
    private void applyFrameRate() {
        if (!streaming || streamFps <= 0) return;
        Display display = getDisplay();
        Display.Mode current = display.getMode();
        Display.Mode best = null;
        for (Display.Mode m : display.getSupportedModes()) {
            if (m.getPhysicalWidth() != current.getPhysicalWidth()
                    || m.getPhysicalHeight() != current.getPhysicalHeight()) continue;
            int r = Math.round(m.getRefreshRate());
            if (r < streamFps - 1 || r % streamFps > 1) continue;
            if (best == null || m.getRefreshRate() < best.getRefreshRate()) best = m;
        }
        WindowManager.LayoutParams lp = getWindow().getAttributes();
        int id = best == null ? 0 : best.getModeId();
        if (lp.preferredDisplayModeId != id) {
            lp.preferredDisplayModeId = id;
            getWindow().setAttributes(lp);
        }
        Surface surface = surfaceView.getHolder().getSurface();
        if (Build.VERSION.SDK_INT >= 30 && surface != null && surface.isValid()) {
            try {
                surface.setFrameRate(streamFps, Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE);
            } catch (RuntimeException e) {
                Log.w(TAG, "setFrameRate", e);
            }
        }
    }

    private final Runnable hideBanner = () -> bannerView.animate().alpha(0f).setDuration(250)
            .withEndAction(() -> bannerView.setVisibility(View.GONE));

    private void showBanner(String text) {
        if (!streaming) {
            if (session != null) {
                pendingBanner = text; // the home screen only says "Starting the display…" now
                return;
            }
            lastReason = text;
            updateHome();
            return;
        }
        bannerView.animate().cancel();
        bannerView.setText(text);
        bannerView.setAlpha(1f);
        bannerView.setVisibility(View.VISIBLE);
        ui.removeCallbacks(hideBanner);
        // Long enough to read: ~3.5 s for a short line, up to 10 s.
        ui.postDelayed(hideBanner, Math.min(10_000, 3_000 + 50L * text.length()));
    }

    // ------------------------------------------------------------------ idle dimming

    /** Any thread: something changed on screen or the user touched it. Cheap (volatile write). */
    private void noteActivity() {
        lastActivityMs = SystemClock.elapsedRealtime();
        if (dimmed) ui.post(undim);
    }

    private final Runnable undim = () -> setDimmed(false);

    private final Runnable idleTick = new Runnable() {
        @Override
        public void run() {
            if (!streaming) return;
            checkIdle();
            ui.postDelayed(this, IdleDim.CHECK_INTERVAL_MS);
        }
    };

    private void checkIdle() {
        // A dialog / the settings sheet on top (no window focus) counts as in use.
        setDimmed(streaming && hasWindowFocus()
                && IdleDim.shouldDim(SystemClock.elapsedRealtime(), lastActivityMs, settings.dimMinutes));
    }

    private void setDimmed(boolean dim) {
        if (dim == dimmed) return;
        dimmed = dim;
        if (dimFade != null) {
            dimFade.cancel();
            dimFade = null;
        }
        if (!dim) {
            setWindowBrightness(WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE);
            return;
        }
        // Fade from (about) the current system brightness; the window has no override yet.
        float from = android.provider.Settings.System.getInt(getContentResolver(),
                android.provider.Settings.System.SCREEN_BRIGHTNESS, 128) / 255f;
        from = Math.min(1f, from);
        if (from <= IdleDim.DIM_BRIGHTNESS) {
            setWindowBrightness(IdleDim.DIM_BRIGHTNESS);
            return;
        }
        dimFade = ValueAnimator.ofFloat(from, IdleDim.DIM_BRIGHTNESS).setDuration(1500);
        dimFade.addUpdateListener(a -> setWindowBrightness((float) a.getAnimatedValue()));
        dimFade.start();
    }

    private void setWindowBrightness(float value) {
        WindowManager.LayoutParams lp = getWindow().getAttributes();
        if (lp.screenBrightness == value) return;
        lp.screenBrightness = value;
        getWindow().setAttributes(lp);
    }

    @Override
    public boolean dispatchTouchEvent(MotionEvent ev) {
        noteActivity();
        return super.dispatchTouchEvent(ev);
    }

    @Override
    public boolean dispatchGenericMotionEvent(MotionEvent ev) {
        noteActivity(); // mouse, pen hover, scroll wheel
        return super.dispatchGenericMotionEvent(ev);
    }

    @Override
    public boolean dispatchKeyEvent(KeyEvent ev) {
        noteActivity();
        return super.dispatchKeyEvent(ev);
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        noteActivity(); // a dialog / the sheet just opened or closed
    }

    private final Runnable statsTick = new Runnable() {
        @Override
        public void run() {
            if (!streaming || !settings.showStats) return;
            int frames = decoder.renderedFrames.getAndSet(0);
            long micros = decoder.decodeMicrosTotal.getAndSet(0);
            StringBuilder sb = new StringBuilder(String.format(Locale.US,
                    "%d×%d @ %d · %.1f fps · decode %.1f ms",
                    streamWidth, streamHeight, streamFps, frames / 1.0,
                    frames > 0 ? micros / 1000.0 / frames : 0.0));
            JSONObject hs = hostStats;
            if (hs != null) {
                sb.append(String.format(Locale.US,
                        "\nMac encode %.1f ms (p95 %.1f) · %.1f Mbit/s · sent %d fps",
                        hs.optDouble("encodeMs", 0), hs.optDouble("encodeP95Ms", 0),
                        hs.optDouble("mbps", 0), hs.optInt("sentFps", 0)));
            }
            GlRenderer gl = glRenderer;
            if (gl != null) {
                long gpuN = gl.gpuSamples.getAndSet(0), gpuT = gl.gpuNanosTotal.getAndSet(0);
                long drawN = gl.drawSamples.getAndSet(0), drawT = gl.drawNanosTotal.getAndSet(0);
                sb.append(String.format(Locale.US, "\nGPU sharpen %.2f ms GPU · %.2f ms draw",
                        gpuN > 0 ? gpuT / 1e6 / gpuN : 0.0, drawN > 0 ? drawT / 1e6 / drawN : 0.0));
            }
            VideoDecoder.Choice d = decoder.choice;
            sb.append('\n').append(streamCodec == null ? "?" : Codecs.name(streamCodec)).append(" · ")
                    .append(d == null ? "no decoder" : d.name + (d.hardware ? " (hardware)" : " (software)"));
            if (hostEncoder != null && !hostEncoder.isEmpty()) sb.append(" · Mac: ").append(hostEncoder);
            Session s = session;
            if (s != null) sb.append(" · ").append(s.link.kind);
            statsView.setText(sb);
            ui.postDelayed(this, 1000);
        }
    };

    private void updateStatsVisibility() {
        boolean show = streaming && settings.showStats;
        statsView.setVisibility(show ? View.VISIBLE : View.GONE);
        ui.removeCallbacks(statsTick);
        if (show) {
            statsView.setText(String.format(Locale.US, "%d×%d @ %d", streamWidth, streamHeight, streamFps));
            ui.postDelayed(statsTick, 1000);
        }
    }

    // ------------------------------------------------------------------ settings + sheet

    private void onSettingsChanged(int what) {
        if (what == SettingsPanel.CHANGED_STREAM && benchmark == null) {
            Session s = session;
            if (s != null) s.send(Protocol.json(Protocol.CONFIG, streamSettingsJson().toString()));
        } else if (what == SettingsPanel.CHANGED_SOUND) {
            if (!settings.sound) audio.release();
            Session s = session;
            if (s != null) {
                try {
                    s.send(Protocol.json(Protocol.CONFIG, new JSONObject().put("audio", settings.sound).toString()));
                } catch (JSONException e) {
                    throw new IllegalStateException(e);
                }
            }
        } else if (what == SettingsPanel.CHANGED_GPU) {
            glFailedThisSession = false;
            reattachOutput();
        }
        if (what == SettingsPanel.CHANGED_INK) ink.setEnabled(settings.inkPreview);
        if (what == SettingsPanel.CHANGED_DIM) {
            noteActivity();
            if (streaming) checkIdle();
        }
        updateStatsVisibility();
        updateHome(); // the capability-check summary is per codec
    }

    private void showStreamSheet() {
        if (sheet != null && sheet.isShowing()) return;
        sheet = new BottomSheetDialog(this);
        View content = getLayoutInflater().inflate(R.layout.sheet_stream, null);
        sheet.setContentView(content);
        sheetSettings = new SettingsPanel(content.findViewById(R.id.sheet_settings), settings,
                this::onSettingsChanged);
        content.findViewById(R.id.back_to_stream).setOnClickListener(v -> sheet.dismiss());
        content.findViewById(R.id.disconnect).setOnClickListener(v -> userDisconnect());
        content.findViewById(R.id.sheet_check).setOnClickListener(v -> startBenchmark());
        BottomSheetBehavior<?> behavior = sheet.getBehavior();
        behavior.setState(BottomSheetBehavior.STATE_EXPANDED);
        behavior.setSkipCollapsed(true);
        behavior.setMaxWidth(Math.round(720 * getResources().getDisplayMetrics().density));
        Window w = sheet.getWindow();
        if (w != null) {
            WindowInsetsControllerCompat c = WindowCompat.getInsetsController(w, w.getDecorView());
            c.setSystemBarsBehavior(WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
            c.hide(WindowInsetsCompat.Type.systemBars());
        }
        sheet.setOnDismissListener(d -> {
            sheetSettings = null;
            homeSettings.refresh();
        });
        sheet.show();
        updateSheetTitle();
    }

    private void updateSheetTitle() {
        if (sheet == null || !sheet.isShowing()) return;
        TextView title = sheet.findViewById(R.id.sheet_title);
        if (title != null) {
            Session s = session;
            title.setText(String.format(Locale.US, "Connected to %s over %s · %d × %d at %d Hz · %s",
                    hostName, s == null ? "?" : s.link.kind, streamWidth, streamHeight, streamFps,
                    streamCodec == null ? "" : Codecs.name(streamCodec)));
        }
    }

    private void userDisconnect() {
        if (sheet != null) sheet.dismiss();
        Session s = session;
        if (s != null) s.close(REASON_USER); // first: BYE to the Mac before the accessory closes
        listenSwitch.setChecked(false); // stops listening until the user turns it back on
    }

    // ------------------------------------------------------------------ home

    private void updateHome() {
        Session s = session;
        String detail = lastReason;
        if (s != null) {
            progress.setVisibility(View.VISIBLE);
            stateView.setText(Link.WIFI.equals(s.link.kind) ? "Connected to " + s.link.address + " over Wi-Fi"
                    : "Connected to your Mac over " + s.link.kind);
            detail = "Starting the display…";
        } else if (listenEnabled && decoder != null) {
            progress.setVisibility(View.VISIBLE);
            stateView.setText(R.string.state_waiting);
        } else {
            progress.setVisibility(View.GONE);
            stateView.setText(R.string.state_off);
            if (decoder != null) {
                detail = REASON_USER.equals(lastReason) || lastReason == null
                        ? getString(R.string.resume_hint) : lastReason + "\n" + getString(R.string.resume_hint);
            }
        }
        detailView.setText(detail);
        detailView.setVisibility(detail == null ? View.GONE : View.VISIBLE);
        listenSwitch.setEnabled(decoder != null);
        checkButton.setEnabled(s != null && decoder != null && benchmark == null);
        resultsButton.setEnabled(!settings.benchResults.isEmpty());
        benchSummary.setText(benchmarkSummary());
    }

    private String benchmarkSummary() {
        if (settings.benchResults.isEmpty()) return getString(R.string.bench_never);
        Benchmark.Result best = Benchmark.recommend(settings.benchResults);
        Benchmark.Result closest = best == null ? Benchmark.closest(settings.benchResults) : null;
        String when = DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT)
                .format(new Date(settings.benchTimeMs));
        return "Checked " + Codecs.name(settings.codec) + " with " + settings.benchHost + ", " + when + ".\n"
                + (best != null ? "Recommended: " + best.combo + "."
                : closest != null ? "Nothing was fully smooth; closest: " + closest.combo + "."
                : "No combination was smooth.");
    }

    // ------------------------------------------------------------------ capability check

    private void startBenchmark() {
        if (benchmark != null || session == null || decoder == null) return;
        if (sheet != null) sheet.dismiss();
        List<Benchmark.Combo> combos = Benchmark.candidates(settings);
        benchCodec = settings.codec;
        Benchmark b = new Benchmark(this, combos, streamSettingsJson());
        benchmark = b;
        benchOverlay.setVisibility(View.VISIBLE);
        benchProgress.setProgressCompat(0, false);
        benchCombo.setText("Starting…");
        updateHome();
        b.start();
    }

    @Override
    public boolean sendConfig(JSONObject config) {
        Session s = session;
        if (s == null) return false;
        s.send(Protocol.json(Protocol.CONFIG, config.toString()));
        return true;
    }

    @Override
    public void onBenchmarkProgress(int index, int total, Benchmark.Combo combo, String phase) {
        float within = "measuring".equals(phase) ? 0.5f : "warming up".equals(phase) ? 0.25f : 0f;
        benchProgress.setProgressCompat(Math.round(1000 * (index + within) / total), true);
        benchCombo.setText(String.format(Locale.US, "%d of %d · %s · %s", index + 1, total, combo, phase));
    }

    @Override
    public void onBenchmarkFinished(List<Benchmark.Result> results, boolean cancelled) {
        benchmark = null;
        benchOverlay.setVisibility(View.GONE);
        if (!cancelled && !results.isEmpty()) {
            settings.saveBenchmark(results, hostName == null ? "your Mac" : hostName, benchCodec);
            homeSettings.refresh();
            showResultsDialog(results, true, benchCodec);
        } else if (cancelled && streaming) {
            showBanner("Capability check cancelled");
        }
        updateHome();
    }

    private void showResultsDialog(List<Benchmark.Result> results, boolean fresh, String codecId) {
        if (results.isEmpty()) return;
        Benchmark.Result best = Benchmark.recommend(results);
        Benchmark.Result pick = best != null ? best : Benchmark.closest(results);
        float density = getResources().getDisplayMetrics().density;
        int pad = Math.round(24 * density);

        android.widget.LinearLayout box = new android.widget.LinearLayout(this);
        box.setOrientation(android.widget.LinearLayout.VERTICAL);
        box.setPadding(pad, Math.round(8 * density), pad, 0);

        TextView summary = new TextView(this);
        summary.setTextAppearance(com.google.android.material.R.style.TextAppearance_Material3_BodyLarge);
        summary.setText(best != null
                ? "Best smooth setting: " + best.combo + "."
                : pick != null
                ? String.format(Locale.US, "Nothing kept decode p95 within one frame. Closest: %s "
                        + "(decode p95 %.1f ms vs %.1f ms budget; occasional stutter).",
                        pick.combo, pick.decodeP95, 1000.0 / pick.combo.fps)
                : "No combination was smooth. Try 30 Hz at the lowest resolution.");
        box.addView(summary);

        android.widget.TableLayout table = new android.widget.TableLayout(this);
        table.setStretchAllColumns(true);
        table.setPadding(0, Math.round(16 * density), 0, 0);
        addRow(table, true, "Resolution", "Hz", "Shown fps", "Decode p50 / p95", "Latency p95",
                "Mac sent / encode p95", "Mbit/s", "Result");
        for (Benchmark.Result r : results) {
            addRow(table, false,
                    r.combo.width + " × " + r.combo.height,
                    String.valueOf(r.combo.fps),
                    String.format(Locale.US, "%.1f", r.renderedFps),
                    String.format(Locale.US, "%.1f / %.1f ms", r.decodeP50, r.decodeP95),
                    String.format(Locale.US, "%.1f ms", r.latencyP95),
                    r.hostSentFps < 0 ? "–" : String.format(Locale.US, "%.0f fps / %.1f ms", r.hostSentFps, r.hostEncodeP95),
                    r.mbps < 0 ? "–" : String.format(Locale.US, "%.1f", r.mbps),
                    r.verdict());
        }
        box.addView(table);

        TextView infoTitle = new TextView(this);
        infoTitle.setTextAppearance(com.google.android.material.R.style.TextAppearance_Material3_LabelLarge);
        infoTitle.setText(R.string.hardware_title);
        infoTitle.setPadding(0, Math.round(20 * density), 0, Math.round(6 * density));
        box.addView(infoTitle);
        TextView info = new TextView(this);
        info.setTypeface(android.graphics.Typeface.MONOSPACE);
        info.setTextSize(12);
        info.setText(tabletInfo);
        info.setTextIsSelectable(true);
        box.addView(info);

        android.widget.ScrollView scroll = new android.widget.ScrollView(this);
        scroll.addView(box);

        MaterialAlertDialogBuilder builder = new MaterialAlertDialogBuilder(this)
                .setTitle((fresh ? "Capability check finished" : "Last capability check")
                        + " · " + Codecs.name(codecId))
                .setView(scroll)
                .setNegativeButton("Close", null);
        if (pick != null) {
            builder.setPositiveButton(best != null ? getString(R.string.use_recommended) : "Use closest", (d, w) -> {
                settings.width = pick.combo.width;
                settings.height = pick.combo.height;
                settings.fps = pick.combo.fps;
                settings.save();
                homeSettings.refresh();
                onSettingsChanged(SettingsPanel.CHANGED_STREAM);
            });
        }
        android.app.Dialog dialog = builder.show();
        Window w = dialog.getWindow();
        if (w != null) {
            w.setLayout(Math.round(getResources().getDisplayMetrics().widthPixels * 0.85f),
                    android.view.ViewGroup.LayoutParams.WRAP_CONTENT);
        }
        if (w != null && streaming) {
            WindowInsetsControllerCompat c = WindowCompat.getInsetsController(w, w.getDecorView());
            c.setSystemBarsBehavior(WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
            c.hide(WindowInsetsCompat.Type.systemBars());
        }
    }

    private void addRow(android.widget.TableLayout table, boolean header, String... cells) {
        android.widget.TableRow row = new android.widget.TableRow(this);
        int p = Math.round(6 * getResources().getDisplayMetrics().density);
        for (String c : cells) {
            TextView t = new TextView(this);
            t.setText(c);
            t.setPadding(0, p, p * 2, p);
            t.setTextAppearance(header
                    ? com.google.android.material.R.style.TextAppearance_Material3_LabelLarge
                    : com.google.android.material.R.style.TextAppearance_Material3_BodyMedium);
            row.addView(t);
        }
        table.addView(row);
    }

    // ------------------------------------------------------------------ decoder probe

    private android.content.SharedPreferences probePrefs() {
        return getSharedPreferences("probe", Context.MODE_PRIVATE);
    }

    /** Usable decoders per the probe (measured hardware/software); codecs it did not test keep the flag-based choice. */
    private java.util.Map<String, VideoDecoder.Choice> decodersFrom(DecoderProbe.Report report) {
        java.util.Map<String, VideoDecoder.Choice> map = new java.util.LinkedHashMap<>();
        for (java.util.Map.Entry<String, java.util.List<VideoDecoder.Choice>> e : candidates.entrySet()) {
            DecoderProbe.Result r = report.results.get(e.getKey());
            if (r == null) {
                map.put(e.getKey(), e.getValue().get(0));
                continue;
            }
            if (!r.usable()) continue;
            for (VideoDecoder.Choice c : e.getValue()) {
                if (c.name.equals(r.name)) map.put(e.getKey(), c.withHardware(DecoderProbe.HARDWARE.equals(r.status)));
            }
        }
        return map;
    }

    private void startProbe() {
        if (probing) return;
        probing = true;
        updateDecoderTable();
        DecoderProbe.runAsync(this, probePrefs(), probeKey, candidates, streamWatch, this::onProbeDone);
    }

    /** A stream overlaps a probe if a session exists at its start or end, or started in between. */
    private final DecoderProbe.StreamWatch streamWatch = new DecoderProbe.StreamWatch() {
        @Override
        public long begin() {
            return session != null ? -1 : sessionEpoch;
        }

        @Override
        public boolean overlapped(long marker) {
            return marker == -1 || session != null || sessionEpoch != marker;
        }
    };

    private void onProbeDone(DecoderProbe.Report report) {
        probing = false;
        if (isDestroyed()) return;
        if (report.provisional) {
            idleProbePending = true;
            if (settings.probe != null && !settings.probe.provisional) {
                // An idle measurement for this system/clip version already exists: prefer it.
                Log.i(TAG, "decoder probe: keeping the idle measurement over a provisional run");
                updateDecoderTable();
                scheduleIdleProbe();
                return;
            }
        } else {
            idleProbePending = false;
        }
        decoders = decodersFrom(report);
        if (decoder != null) decoder.setDecoders(decoders);
        String moved = settings.setDecoders(decoders, report);
        homeSettings.refresh();
        if (sheetSettings != null) sheetSettings.refresh();
        updateDecoderTable();
        refreshTabletInfo();
        updateHome();
        if (moved != null) {
            SettingsPanel.showSnackbar(findViewById(R.id.root), moved);
            onSettingsChanged(SettingsPanel.CHANGED_STREAM);
        }
        scheduleIdleProbe();
    }

    /** Re-measure once the app has been idle (no session) for a few seconds. */
    private void scheduleIdleProbe() {
        ui.removeCallbacks(idleProbe);
        if (idleProbePending) ui.postDelayed(idleProbe, IDLE_PROBE_DELAY_MS);
    }

    private static final long IDLE_PROBE_DELAY_MS = 3000;

    private final Runnable idleProbe = () -> {
        if (!idleProbePending || session != null || probing || isDestroyed()) return;
        Log.i(TAG, "decoder probe: re-measuring while idle (last run overlapped a stream)");
        startProbe();
    };

    private void refreshTabletInfo() {
        java.util.Map<String, VideoDecoder.Choice> snapshot = decoders;
        new Thread(() -> {
            String info = Capabilities.describe(settings, snapshot);
            ui.post(() -> {
                tabletInfo = info;
                tabletInfoView.setText(info);
            });
        }, "androidfinder-caps").start();
    }

    /** Codec · decoder · kind · measured speed at the clip size · max size. */
    private void updateDecoderTable() {
        decoderTable.removeAllViews();
        addRow(decoderTable, true, "Codec", "Decoder", "Kind", "At 1920 × 1200", "Max size");
        DecoderProbe.Report report = settings.probe;
        for (java.util.Map.Entry<String, java.util.List<VideoDecoder.Choice>> e : candidates.entrySet()) {
            String id = e.getKey();
            DecoderProbe.Result r = report == null ? null : report.results.get(id);
            VideoDecoder.Choice first = e.getValue().get(0);
            String name = r != null ? r.name : first.name;
            String kind;
            String speed;
            if (r == null) {
                kind = (first.flagHardware ? "hardware" : "software") + (probing ? " (checking…)" : " (claimed)");
                speed = probing ? "measuring…" : "–";
            } else if (!r.usable()) {
                kind = "unusable";
                speed = r.note;
            } else {
                kind = r.status + (r.note.isEmpty() ? "" : " (" + r.note + ")");
                speed = String.format(Locale.US, "%.0f fps · single frame %.1f ms", r.fps, r.isolatedMs)
                        + (report.provisional ? "\nmeasured during a stream (provisional)" : "");
            }
            boolean software = r != null ? DecoderProbe.SOFTWARE.equals(r.status) : !first.flagHardware;
            // Software decoders' advertised limits are nominal and ignored (dav1d says 2048²).
            String max = software ? "no fixed limit (software)"
                    : r != null && r.maxWidth > 0 ? r.maxWidth + " × " + r.maxHeight
                    : first.caps != null ? first.caps.getSupportedWidths().getUpper() + " × "
                    + first.caps.getSupportedHeights().getUpper() : "–";
            addRow(decoderTable, false, Codecs.name(id), name, kind, speed, max);
        }
        if (probing) {
            probeStatus.setText("Checking which decoders really work and how fast…");
        } else if (report != null && report.provisional) {
            probeStatus.setText("Speeds were measured during a stream, so they are provisional; "
                    + "they are re-measured automatically when nothing is streaming.");
        } else if (report != null) {
            probeStatus.setText(String.format(Locale.US, "Measured by decoding a short desktop clip (%d ms%s).",
                    report.elapsedMs, report.cached ? ", cached for this system version" : ""));
        } else {
            probeStatus.setText("Not measured yet.");
        }
        recheckButton.setEnabled(!probing);
    }

    private void refreshAddresses() {
        StringBuilder sb = new StringBuilder();
        try {
            for (NetworkInterface ni : Collections.list(NetworkInterface.getNetworkInterfaces())) {
                if (!ni.isUp() || ni.isLoopback()) continue;
                for (InetAddress a : Collections.list(ni.getInetAddresses())) {
                    if (!(a instanceof Inet4Address) || a.isLoopbackAddress()) continue;
                    if (sb.length() > 0) sb.append('\n');
                    sb.append(a.getHostAddress()).append(':').append(Protocol.PORT);
                }
            }
        } catch (Exception e) {
            Log.w(TAG, "interfaces", e);
        }
        addressesView.setText(sb.length() > 0 ? sb : getString(R.string.no_wifi));
    }

    /** USB runs as an accessory without setup; USB debugging is only a note. Re-read on resume. */
    private void refreshUsbSetup() {
        usbNoteView.setText(UsbSetup.of(android.provider.Settings.Global.getInt(getContentResolver(),
                android.provider.Settings.Global.ADB_ENABLED, 0) != 0).note);
    }

    // ------------------------------------------------------------------ connect over

    private static int linkButton(String mode) {
        switch (mode) {
            case LinkPolicy.USB: return R.id.link_usb;
            case LinkPolicy.WIFI: return R.id.link_wifi;
            default: return R.id.link_auto;
        }
    }

    /** The note under "Connect over"; the setup section that does not apply is greyed. */
    private void bindLink() {
        String mode = settings.link;
        linkHint.setText(LinkPolicy.USB.equals(mode) ? R.string.link_hint_usb
                : LinkPolicy.WIFI.equals(mode) ? R.string.link_hint_wifi : R.string.link_hint_auto);
        wifiSection.setAlpha(LinkPolicy.advertises(mode) ? 1f : 0.38f);
        usbSection.setAlpha(LinkPolicy.opensAccessory(mode) ? 1f : 0.38f);
    }

    /**
     * UI thread: applies at once. A session over a link the new setting does not allow ends
     * (BYE first, before the accessory closes), so the Mac reconnects over the other one.
     */
    private void setLink(String mode) {
        if (mode.equals(settings.link)) return;
        settings.link = mode;
        settings.save();
        linkMode = mode;
        Log.i(TAG, "connect over: " + mode);
        Session s = session;
        if (s != null && !LinkPolicy.allowed(mode, s.link.kind, cablePresent())) {
            s.close(LinkPolicy.switchReason(mode));
        }
        if (LinkPolicy.opensAccessory(mode)) tryAccessory(); else closeAccessory();
        if (listening) {
            if (LinkPolicy.advertises(mode)) registerNsd(); else unregisterNsd();
        }
        bindLink();
        updateHome();
    }
}
