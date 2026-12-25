require "kubernetes"

# Thread-safe mapping of Pod IP to Pod metadata.
#
# Kept current by watch events (`apply`/`remove`) and periodically corrected
# from a complete pod list (`reconcile`).
class PodMap
  FINISHED_PHASES = {"Succeeded", "Failed"}

  @pods = Hash(String, Kubernetes::Pod::Metadata).new
  # IPs changed by watch events while a pod list is in flight
  @touched = Set(String).new
  @mutex = Mutex.new

  def apply(pod : Kubernetes::Pod) : Nil
    return remove(pod) if finished?(pod)
    return unless ip = pod_ip(pod)

    @mutex.synchronize do
      @pods[ip] = pod.metadata
      @touched << ip
    end
  end

  def remove(pod : Kubernetes::Pod) : Nil
    return unless ip = pod_ip(pod)

    @mutex.synchronize do
      # The IP may already have been reassigned to a newer pod
      next unless @pods[ip]?.try(&.uid) == pod.metadata.uid
      @pods.delete(ip)
      @touched << ip
    end
  end

  # Replace the map with the pods returned by the block. IPs changed by watch
  # events while the block runs keep their (newer) state.
  # Returns the number of entries that had to be corrected.
  def reconcile(& : -> Enumerable(Kubernetes::Pod)) : Int32
    @mutex.synchronize { @touched.clear }

    listed = Hash(String, Kubernetes::Pod::Metadata).new
    yield.each do |pod|
      next if finished?(pod)
      next unless ip = pod_ip(pod)
      listed[ip] = pod.metadata
    end

    @mutex.synchronize do
      @touched.each do |ip|
        if current = @pods[ip]?
          listed[ip] = current
        else
          listed.delete(ip)
        end
      end

      corrected = (listed.keys | @pods.keys).count { |ip| listed[ip]?.try(&.uid) != @pods[ip]?.try(&.uid) }
      @pods = listed
      corrected
    end
  end

  def []?(ip : String) : Kubernetes::Pod::Metadata?
    @mutex.synchronize { @pods[ip]? }
  end

  def to_h(namespace : String? = nil) : Hash(String, Kubernetes::Pod::Metadata)
    @mutex.synchronize do
      namespace ? @pods.select { |_, metadata| metadata.namespace == namespace } : @pods.dup
    end
  end

  def size : Int32
    @mutex.synchronize { @pods.size }
  end

  # Finished pods keep their IP in `status` although it can be reassigned
  private def finished?(pod) : Bool
    FINISHED_PHASES.includes?(pod.status["phase"]?.try(&.as_s?))
  end

  private def pod_ip(pod) : String?
    ip = pod.status["podIP"]?.try(&.as_s?)
    # hostNetwork pods share the node's IP; skip them
    ip unless ip == pod.status["hostIP"]?.try(&.as_s?)
  end
end
