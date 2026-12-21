package model

import (
	"encoding/json"
	"reflect"
	"testing"

	"github.com/shirou/gopsutil/v3/net"
)

// Fails if a field of the gopsutil struct is not copied (also notices fields added by a gopsutil bump).
func TestIOCountersFromGopsutilCopiesEveryField(t *testing.T) {
	var src net.IOCountersStat
	sv := reflect.ValueOf(&src).Elem()
	for i := 0; i < sv.NumField(); i++ { // distinct non-zero value per field
		switch f := sv.Field(i); f.Kind() {
		case reflect.String:
			f.SetString("eth0")
		case reflect.Uint64:
			f.SetUint(uint64(i + 1))
		default:
			t.Fatalf("unhandled kind %s for field %s: extend this test and IOCountersFromGopsutil", f.Kind(), sv.Type().Field(i).Name)
		}
	}

	dst := reflect.ValueOf(IOCountersFromGopsutil(src))
	for i := 0; i < sv.NumField(); i++ {
		name := sv.Type().Field(i).Name
		d := dst.FieldByName(name)
		if !d.IsValid() {
			t.Fatalf("model.IOCountersStat has no field %s", name)
		}
		if !reflect.DeepEqual(d.Interface(), sv.Field(i).Interface()) {
			t.Errorf("field %s not copied: got %v want %v", name, d.Interface(), sv.Field(i).Interface())
		}
	}
}

func TestIOCountersFromGopsutil(t *testing.T) {
	got := IOCountersFromGopsutil(net.IOCountersStat{Name: "eth0", BytesSent: 1, BytesRecv: 2, PacketsSent: 3, PacketsRecv: 4,
		Errin: 5, Errout: 6, Dropin: 7, Dropout: 8, Fifoin: 9, Fifoout: 10})
	if got.State != "" || got.Time != 0 {
		t.Fatalf("State/Time must be left for the caller: %+v", got)
	}
	b, _ := json.Marshal(got)
	const want = `{"name":"eth0","bytesSent":1,"bytesRecv":2,"packetsSent":3,"packetsRecv":4,"errin":5,"errout":6,"dropin":7,"dropout":8,"fifoin":9,"fifoout":10,"state":"","time":0}`
	if string(b) != want {
		t.Fatalf("JSON changed:\n got %s\nwant %s", b, want)
	}
}
