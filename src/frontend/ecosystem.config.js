module.exports = {
  apps: [{
    name: "carshub-frontend",
    script: "node_modules/next/dist/bin/next",
    args: "start -p 3000",
    cwd: "/nodeapp",
    watch: false,
    autorestart: true,
    max_restarts: 10,
    env: {
      NODE_ENV: "production",
      PORT: 3000,
    },
  }],
};