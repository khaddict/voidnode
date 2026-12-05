module.exports = {
    apps: [
        {
            name: "uptime-kuma",
            script: "./server/server.js",
            env: {
                UPTIME_KUMA_HOST: "127.0.0.1",
                UPTIME_KUMA_TRUST_PROXY: "1"
            }
        },
    ],
};
