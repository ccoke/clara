FROM golang:1.26.11-alpine AS build
WORKDIR /src
ARG GOPROXY=https://proxy.golang.org,direct
COPY server/go.mod server/go.sum ./
RUN go mod download
COPY server/ ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o /out/clara .

FROM node:22-alpine AS web-assets
WORKDIR /src/web/captcha-ui
COPY web/captcha-ui/package.json web/captcha-ui/package-lock.json ./
RUN npm ci
COPY web/captcha-ui/ ./
RUN npm run build

FROM alpine:3.23
RUN apk add --no-cache ffmpeg mesa-va-gallium ca-certificates && adduser -D -u 10001 clara && mkdir -p /data /app/web && chown -R clara:clara /data /app
COPY --from=build /out/clara /app/clara
COPY web/ /app/web/
COPY --from=web-assets /src/web/vendor/clara-captcha.js /app/web/vendor/clara-captcha.js
COPY --from=web-assets /src/web/vendor/clara-web-captcha.css /app/web/vendor/clara-web-captcha.css
RUN chmod 755 /app/clara && chmod -R 755 /app/web
USER clara
ENV CLARA_DATA=/data CLARA_ADDR=:8080
EXPOSE 8080
ENTRYPOINT ["/app/clara"]
