require "spec"
require "../src/pod_map"

private def pod(name : String, ip : String?, *, phase = "Running", host_ip = "10.2.0.1")
  # Stable UID per name
  uid = UUID.v5(name, UUID.empty)
  Kubernetes::Pod.from_json({
    metadata: {name: name, namespace: "ns-#{name}", uid: uid.to_s, resourceVersion: "1", creationTimestamp: "2026-01-01T00:00:00Z"},
    spec:     {
      containers:                    [] of String,
      dnsPolicy:                     "ClusterFirst",
      schedulerName:                 "default-scheduler",
      securityContext:               {} of String => String,
      terminationGracePeriodSeconds: 30,
      tolerations:                   [] of String,
    },
    status: {phase: phase, podIP: ip, hostIP: host_ip}.to_h.compact,
  }.to_json)
end

describe PodMap do
  it "maps running pods by IP" do
    map = PodMap.new
    map.apply pod("a", "10.42.0.1")
    map["10.42.0.1"]?.try(&.name).should eq("a")
    map.to_h("ns-a").size.should eq(1)
    map.to_h("other").size.should eq(0)
  end

  it "ignores hostNetwork pods and pods without an IP" do
    map = PodMap.new
    map.apply pod("host", "10.2.0.1")
    map.apply pod("pending", nil, phase: "Pending")
    map.size.should eq(0)
  end

  it "drops a pod once it finishes" do
    map = PodMap.new
    map.apply pod("a", "10.42.0.1")
    map.apply pod("a", "10.42.0.1", phase: "Failed")
    map.size.should eq(0)
  end

  it "keeps the new owner of a reused IP when the old pod finishes or is deleted" do
    map = PodMap.new
    map.apply pod("old", "10.42.0.1")
    map.apply pod("new", "10.42.0.1")
    map.apply pod("old", "10.42.0.1", phase: "Succeeded")
    map.remove pod("old", "10.42.0.1")
    map["10.42.0.1"]?.try(&.name).should eq("new")
  end

  describe "#reconcile" do
    it "adds missing, removes stale and replaces wrong entries" do
      map = PodMap.new
      map.apply pod("same", "10.42.0.1")
      map.apply pod("gone", "10.42.0.2")
      map.apply pod("old", "10.42.0.3")

      corrected = map.reconcile do
        [
          pod("same", "10.42.0.1"),
          pod("new", "10.42.0.3"),
          pod("old", "10.42.0.3", phase: "Failed"),
          pod("missing", "10.42.0.4"),
        ]
      end

      corrected.should eq(3)
      map.to_h.transform_values(&.name).should eq({
        "10.42.0.1" => "same", "10.42.0.3" => "new", "10.42.0.4" => "missing",
      })
    end

    it "keeps watch events that arrive while listing" do
      map = PodMap.new
      map.apply pod("deleted", "10.42.0.1")

      map.reconcile do
        map.remove pod("deleted", "10.42.0.1")
        map.apply pod("created", "10.42.0.2")
        [pod("deleted", "10.42.0.1")]
      end

      map.to_h.transform_values(&.name).should eq({"10.42.0.2" => "created"})
    end

    it "leaves the map untouched when listing fails" do
      map = PodMap.new
      map.apply pod("a", "10.42.0.1")
      expect_raises(IO::Error) { map.reconcile { raise IO::Error.new("API down") } }
      map.size.should eq(1)
    end
  end
end
