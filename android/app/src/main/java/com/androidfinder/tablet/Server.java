package com.androidfinder.tablet;

import android.util.Log;

import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;

/** Accept loop on TCP 1450 (all interfaces). Hands each socket to {@link Handler#onAccept}. */
final class Server {
    private static final String TAG = "AndroidFinder.Server";

    interface Handler {
        /** Called on the accept thread. Return false to refuse (the socket is closed). */
        boolean onAccept(Socket socket);
        void onListenError(String message);
    }

    private final Handler handler;
    private volatile boolean running;
    private volatile ServerSocket serverSocket;
    private Thread thread;

    Server(Handler handler) {
        this.handler = handler;
    }

    synchronized void start() {
        if (running) return;
        running = true;
        thread = new Thread(this::loop, "androidfinder-accept");
        thread.start();
    }

    synchronized void stop() {
        running = false;
        ServerSocket s = serverSocket;
        if (s != null) {
            try {
                s.close();
            } catch (IOException ignored) {
            }
        }
        if (thread != null) thread.interrupt();
        thread = null;
    }

    private void loop() {
        while (running) {
            ServerSocket s = null;
            try {
                s = new ServerSocket();
                s.setReuseAddress(true);
                s.bind(new InetSocketAddress(Protocol.PORT));
                serverSocket = s;
                if (!running) break;
                Log.i(TAG, "listening on " + Protocol.PORT);
                while (running) {
                    Socket c = s.accept();
                    boolean taken = false;
                    try {
                        taken = running && handler.onAccept(c);
                    } finally {
                        if (!taken) {
                            Log.i(TAG, "refused extra connection from " + c.getInetAddress());
                            try { c.close(); } catch (IOException ignored) {}
                        }
                    }
                }
            } catch (IOException e) {
                if (!running) break;
                Log.w(TAG, "listen failed", e);
                handler.onListenError("Cannot listen on port " + Protocol.PORT + ": " + e.getMessage());
                try {
                    Thread.sleep(1000);
                } catch (InterruptedException ie) {
                    break;
                }
            } finally {
                if (s != null) {
                    try { s.close(); } catch (IOException ignored) {}
                }
                serverSocket = null;
            }
        }
    }
}
