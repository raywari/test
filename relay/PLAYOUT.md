# Delayed HLS playout on the relay host

The raw capture and public playout are independent. A frozen raw edge does not stop playback: the host releases already recorded segments using each segment's declared media duration and a monotonic clock. A fresh installation seeds at a nominal two-hour media offset when that much recording exists. Playback never goes back to rebuild that reserve. If recording is unavailable longer than the remaining buffer, missing content cannot be supplied.

The host requires Python 3, systemd, the existing `ubuntu` account, and the same persistent `live` directory mounted by the container. To install from the repository root **on the relay host**:

```sh
sudo install -d -m 0755 /usr/local/lib/u-relay
sudo install -m 0644 relay/playout.py relay/playout_check.py /usr/local/lib/u-relay/
sudo install -d -o ubuntu -g ubuntu -m 0755 /home/ubuntu/u-relay-state/live/.playout
sudo install -m 0644 relay/u-playout.service /etc/systemd/system/
sudo install -d -m 0755 /etc/systemd/system/u-selfcheck.service.d
sudo install -m 0644 relay/40-playout-health.conf /etc/systemd/system/u-selfcheck.service.d/
sudo systemctl daemon-reload && sudo systemctl enable --now u-playout.service
```

The container's `relay/nginx.conf` selects the host-generated file for the two delayed public index URLs. Segment URLs, the live feed and guide do not change. While preparing a rollout, verify both shadow windows overlap the old window; then use `nginx -t` and a graceful reload. Without an initial clock file the legacy route remains available. The selfcheck systemd drop-in reports the age of the actual clock output and tests the served index and a TS packet after the existing checks. No single-channel failure triggers a container restart from this check.

```sh
PYTHONPATH=relay python3 -B -m unittest discover -s tests -p 'test_playout*.py'
python3 -B /usr/local/lib/u-relay/playout_check.py --live /home/ubuntu/u-relay-state/live
systemctl status u-playout.service
```
