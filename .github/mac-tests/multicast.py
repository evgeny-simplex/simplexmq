import socket
import struct

GROUP = "224.0.0.251"
PORT = 5227

r = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
r.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
r.bind((GROUP, PORT))
mreq = struct.pack("4s4s", socket.inet_aton(GROUP), socket.inet_aton("0.0.0.0"))
r.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq)
r.settimeout(3)

s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.connect((GROUP, PORT))
try:
    print("sent", s.send(b"announce"))
except OSError as e:
    print("send error", e)
try:
    print("received", r.recvfrom(100))
except OSError as e:
    print("receive error", e)
