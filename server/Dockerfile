FROM golang:1.27 AS build
WORKDIR /src
COPY go.mod ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /talkback .

FROM gcr.io/distroless/static-debian12
COPY --from=build /talkback /talkback
ENV DATA_DIR=/data
EXPOSE 8080
ENTRYPOINT ["/talkback"]
