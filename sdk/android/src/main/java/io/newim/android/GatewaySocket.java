package io.newim.android;

import android.os.Build;

import java.net.URI;
import java.nio.charset.CharacterCodingException;
import java.security.GeneralSecurityException;
import java.util.concurrent.TimeUnit;

import javax.net.ssl.HttpsURLConnection;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLEngine;
import javax.net.ssl.SSLParameters;

import io.netty.bootstrap.Bootstrap;
import io.netty.channel.Channel;
import io.netty.channel.ChannelFuture;
import io.netty.channel.ChannelHandlerContext;
import io.netty.channel.ChannelInitializer;
import io.netty.channel.ChannelOption;
import io.netty.channel.FixedRecvByteBufAllocator;
import io.netty.channel.SimpleChannelInboundHandler;
import io.netty.channel.nio.NioEventLoopGroup;
import io.netty.channel.socket.nio.NioSocketChannel;
import io.netty.handler.codec.TooLongFrameException;
import io.netty.handler.codec.http.DefaultHttpHeaders;
import io.netty.handler.codec.http.FullHttpResponse;
import io.netty.handler.codec.http.HttpClientCodec;
import io.netty.handler.codec.http.HttpHeaderNames;
import io.netty.handler.codec.http.HttpObjectAggregator;
import io.netty.handler.codec.http.websocketx.CloseWebSocketFrame;
import io.netty.handler.codec.http.websocketx.CorruptedWebSocketFrameException;
import io.netty.handler.codec.http.websocketx.PingWebSocketFrame;
import io.netty.handler.codec.http.websocketx.PongWebSocketFrame;
import io.netty.handler.codec.http.websocketx.TextWebSocketFrame;
import io.netty.handler.codec.http.websocketx.WebSocketClientHandshaker;
import io.netty.handler.codec.http.websocketx.WebSocketClientHandshakerFactory;
import io.netty.handler.codec.http.websocketx.WebSocketFrameAggregator;
import io.netty.handler.codec.http.websocketx.WebSocketHandshakeException;
import io.netty.handler.codec.http.websocketx.WebSocketVersion;
import io.netty.handler.ssl.SslHandler;
import io.netty.handler.ssl.SslHandshakeCompletionEvent;
import io.netty.handler.timeout.ReadTimeoutHandler;
import io.netty.util.concurrent.DefaultThreadFactory;

final class GatewaySocket implements AutoCloseable {
    private static final int MAX_MESSAGE = HttpTransport.MAX_BODY;

    interface Listener {
        void opened(String protocol);
        void frame(String body, Runnable processed);
        void closed(int code, String reason);
        void failed(String reason);
    }

    interface Subscription {
        void complete(boolean written);
    }

    private final Channel channel;

    GatewaySocket(NioEventLoopGroup group, URI uri, String protocol, String bearer, Listener listener) {
        String peer = uri.getHost();
        String host = peer.startsWith("[") ? peer.substring(1, peer.length() - 1) : peer;
        int port = uri.getPort() < 0 ? 443 : uri.getPort();
        DefaultHttpHeaders headers = new DefaultHttpHeaders();
        headers.set(HttpHeaderNames.AUTHORIZATION, "Bearer " + bearer);
        WebSocketClientHandshaker handshaker = WebSocketClientHandshakerFactory.newHandshaker(
                uri, WebSocketVersion.V13, protocol, false, headers, MAX_MESSAGE,
                true, false, 0L, false, false);
        Inbound inbound = new Inbound(handshaker, host, listener);

        FixedRecvByteBufAllocator receive = new FixedRecvByteBufAllocator(16 * 1024);
        receive.maxMessagesPerRead(1);
        ChannelFuture connection = new Bootstrap().group(group).channel(NioSocketChannel.class)
                .option(ChannelOption.CONNECT_TIMEOUT_MILLIS, 10_000)
                .option(ChannelOption.RCVBUF_ALLOCATOR, receive)
                .handler(new ChannelInitializer<Channel>() {
                    @Override
                    protected void initChannel(Channel socket) throws GeneralSecurityException {
                        SSLEngine engine = SSLContext.getDefault().createSSLEngine(host, port);
                        engine.setUseClientMode(true);
                        if (Build.VERSION.SDK_INT >= 24) {
                            SSLParameters parameters = engine.getSSLParameters();
                            parameters.setEndpointIdentificationAlgorithm("HTTPS");
                            engine.setSSLParameters(parameters);
                        }
                        socket.pipeline().addLast(new SslHandler(engine), new HttpClientCodec(),
                                new HttpObjectAggregator(16 * 1024), new WebSocketFrameAggregator(MAX_MESSAGE),
                                new ReadTimeoutHandler(45), inbound);
                    }
                }).connect(host, port);
        channel = connection.channel();
        connection.addListener(future -> {
            if (!future.isSuccess()) {
                inbound.fail("temporary");
            }
        });
    }

    static NioEventLoopGroup newGroup() {
        return new NioEventLoopGroup(1, new DefaultThreadFactory("newim-wss", true));
    }

    void subscribe(String body, Subscription result) {
        channel.writeAndFlush(new TextWebSocketFrame(body))
                .addListener(future -> result.complete(future.isSuccess()));
    }

    @Override
    public void close() {
        channel.close();
    }

    private static final class Inbound extends SimpleChannelInboundHandler<Object> {
        private final WebSocketClientHandshaker handshaker;
        private final String host;
        private final Listener listener;
        private boolean terminal;
        private int pending;

        Inbound(WebSocketClientHandshaker handshaker, String host, Listener listener) {
            this.handshaker = handshaker;
            this.host = host;
            this.listener = listener;
        }

        @Override
        public void userEventTriggered(ChannelHandlerContext context, Object event) {
            if (event instanceof SslHandshakeCompletionEvent) {
                SslHandshakeCompletionEvent handshake = (SslHandshakeCompletionEvent) event;
                SslHandler tls = context.pipeline().get(SslHandler.class);
                if (!handshake.isSuccess() || (Build.VERSION.SDK_INT < 24
                        && !HttpsURLConnection.getDefaultHostnameVerifier().verify(host, tls.engine().getSession()))) {
                    fail("temporary");
                    context.close();
                    return;
                }
                handshaker.handshake(context.channel()).addListener(result -> {
                    if (!result.isSuccess()) {
                        fail("temporary");
                        context.close();
                    }
                });
            }
            context.fireUserEventTriggered(event);
        }

        @Override
        protected void channelRead0(ChannelHandlerContext context, Object message) {
            if (terminal) {
                return;
            }
            if (!handshaker.isHandshakeComplete()) {
                acceptUpgrade(context, message);
            } else if (message instanceof TextWebSocketFrame) {
                acceptFrame(context, (TextWebSocketFrame) message);
            } else if (message instanceof PingWebSocketFrame) {
                PingWebSocketFrame ping = (PingWebSocketFrame) message;
                context.writeAndFlush(new PongWebSocketFrame(ping.content().retain()));
            } else if (message instanceof CloseWebSocketFrame) {
                CloseWebSocketFrame close = (CloseWebSocketFrame) message;
                terminal = true;
                listener.closed(Math.max(0, close.statusCode()), close.reasonText());
                context.close();
            } else if (!(message instanceof PongWebSocketFrame)) {
                fail("protocol");
                context.close();
            }
        }

        private void acceptFrame(ChannelHandlerContext context, TextWebSocketFrame frame) {
            final String body;
            try {
                body = HttpTransport.utf8(frame.content().nioBuffer());
            } catch (CharacterCodingException invalid) {
                fail("protocol");
                context.close();
                return;
            }
            pending++;
            listener.frame(body, () -> context.executor().execute(() -> processed(context)));
        }

        private void acceptUpgrade(ChannelHandlerContext context, Object message) {
            if (!(message instanceof FullHttpResponse)) {
                fail("protocol");
                context.close();
                return;
            }
            FullHttpResponse response = (FullHttpResponse) message;
            int status = response.status().code();
            if (status != 101) {
                fail(status == 401 ? "unauthorized" : "temporary");
                context.close();
                return;
            }
            try {
                handshaker.finishHandshake(context.channel(), response);
            } catch (WebSocketHandshakeException invalid) {
                fail("protocol");
                context.close();
                return;
            }
            context.channel().config().setAutoRead(false);
            listener.opened(handshaker.actualSubprotocol());
        }

        @Override
        public void channelReadComplete(ChannelHandlerContext context) {
            if (handshaker.isHandshakeComplete() && pending == 0 && !terminal) {
                context.read();
            }
            context.fireChannelReadComplete();
        }

        private void processed(ChannelHandlerContext context) {
            pending--;
            if (pending == 0 && !terminal) {
                context.read();
            }
        }

        @Override
        public void channelInactive(ChannelHandlerContext context) {
            fail("temporary");
            context.fireChannelInactive();
        }

        @Override
        public void exceptionCaught(ChannelHandlerContext context, Throwable error) {
            String reason = error instanceof TooLongFrameException || error instanceof CorruptedWebSocketFrameException
                    ? "protocol" : "temporary";
            fail(reason);
            context.close();
        }

        void fail(String reason) {
            if (!terminal) {
                terminal = true;
                listener.failed(reason);
            }
        }
    }
}
