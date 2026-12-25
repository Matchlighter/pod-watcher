require "http/server"
require "json"
require "log"
require "kubernetes"
require "./src/pod_map"

# Pod Watcher Microservice
# Watches Kubernetes pods and maintains a mapping of Pod IPs to metadata.
# Provides a REST API to query pod information by IP address.

Log.setup_from_env

class PodWatcher
  RECONCILE_INTERVAL = 30.seconds
  # A reconcile attempt taking longer than this is hung, not just failing
  STALL_THRESHOLD = 3.minutes

  getter pods = PodMap.new
  @k8s : Kubernetes::Client
  @last_attempt : Time::Span = Time.monotonic

  def initialize
    @k8s = Kubernetes::Client.new
    Log.info { "Loaded Kubernetes configuration" }
  end

  def start
    Log.info { "Starting pod watcher..." }
    spawn { watch_loop }
    spawn { reconcile_loop }
  end

  # Whether the reconcile loop is still making progress. API errors don't count
  # as a stall: restarting would only discard a map that's still useful.
  def alive? : Bool
    Time.monotonic - @last_attempt < STALL_THRESHOLD
  end

  private def watch_loop
    loop do
      @k8s.watch_pods do |watch|
        pod = watch.object
        Log.debug { "#{watch.type} #{pod.metadata.namespace}/#{pod.metadata.name} podIP=#{pod.status["podIP"]?}" }

        case watch
        when .added?, .modified? then @pods.apply(pod)
        when .deleted?           then @pods.remove(pod)
        end
      end
    rescue ex
      Log.error(exception: ex) { "Pod watch failed; restarting" }
    ensure
      sleep 1.second
    end
  end

  # Backstop for anything the watch misses
  private def reconcile_loop
    loop do
      corrected = @pods.reconcile { @k8s.pods(namespace: nil) }
      Log.info { "Reconcile corrected #{corrected} entries (#{@pods.size} pods)" } if corrected > 0
    rescue ex
      Log.error(exception: ex) { "Reconcile failed; keeping current map" }
    ensure
      @last_attempt = Time.monotonic
      sleep RECONCILE_INTERVAL
    end
  end
end

# Create global pod watcher instance
pod_watcher = PodWatcher.new
pod_watcher.start

# HTTP Server
port = ENV.fetch("PORT", "8080").to_i
host = ENV.fetch("HOST", "0.0.0.0")

server = HTTP::Server.new do |context|
  case {context.request.method, context.request.path}
  when {"GET", "/health"}
    context.response.content_type = "application/json"
    alive = pod_watcher.alive?
    context.response.status_code = alive ? 200 : 503
    context.response.print({"status" => alive ? "healthy" : "stalled", "pod_count" => pod_watcher.pods.size}.to_json)
  when {"GET", "/ready"}
    context.response.content_type = "application/json"
    if pod_watcher.pods.size > 0
      context.response.status_code = 200
      context.response.print({"status" => "ready", "pod_count" => pod_watcher.pods.size}.to_json)
    else
      context.response.status_code = 503
      context.response.print({"status" => "not ready", "pod_count" => 0}.to_json)
    end
  when {"GET", "/pod"}
    ip = context.request.query_params["ip"]?

    if ip.nil?
      context.response.content_type = "application/json"
      context.response.status_code = 400
      context.response.print({"error" => "IP parameter is required"}.to_json)
    elsif metadata = pod_watcher.pods[ip]?
      context.response.content_type = "application/json"
      context.response.status_code = 200
      context.response.print(metadata.to_json)
    else
      context.response.content_type = "application/json"
      context.response.status_code = 404
      context.response.print({"error" => "No pod found with IP #{ip}"}.to_json)
    end
  when {"GET", "/pods"}
    namespace = context.request.query_params["namespace"]?
    pods = pod_watcher.pods.to_h(namespace)

    context.response.content_type = "application/json"
    context.response.status_code = 200
    context.response.print({"pods" => pods, "count" => pods.size}.to_json)
  else
    context.response.status_code = 404
    context.response.print("Not Found")
  end
end

address = server.bind_tcp host, port
Log.info { "Pod Watcher Microservice starting on #{address}" }
server.listen
