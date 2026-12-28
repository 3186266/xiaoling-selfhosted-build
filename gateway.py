#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
小零助手 · 自建历史数据网关 v2（把离谱汽车轨迹服务端的数据翻译成小零助手 App 需要的接口）

监听端口：7862（默认，env LISTEN_PORT）
上游：TRACKER_URL（默认 http://127.0.0.1:7860） + X-Tracker-Secret: TRACKER_SECRET

实现的接口（App 请求都带 /api 前缀，这里自动剥掉）：
  POST /v1/auth/provider-session | /review/login | /sms/login | /review/send | /sms/send | /logout
  GET  /v1/vehicles?cached=true
  GET  /v1/vehicles/{vid}/snapshot | live | collector-status | subscription | spec | tariff
       | referral | battery-health | maintenance | charge-notifications | recording | wallet
       | charge-mileage-baseline | trips/statistics | credential 等
  GET  /v1/vehicles/{vid}/trips?limit=&cursor=&startMs=&endMs=&status=
  GET  /v1/vehicles/{vid}/trips/{record_id}?includePoints=
  GET  /v1/vehicles/{vid}/trips/{record_id}/points?limit=&cursor=
  GET  /v1/vehicles/{vid}/trips/deletions
  POST /v1/vehicles/{vid}/trips/{record_id}/finish
  DELETE /v1/vehicles/{vid}/trips/{record_id}
  GET  /v1/vehicles/{vid}/charges?limit=&cursor= 及 /charges/{id}[/points]
  GET/POST/DELETE /v1/vehicles/{vid}/history-merges
  （兼容旧路径：/api/records 、/api/points 、/api/charges）
所有响应统一包在 {"code":200,"message":"ok","data":...} 里；
未识别的路径也会回 200 + {"code":200,"data":{}} 并写日志 UNKNOWN，方便按真实请求补映射。
"""
import json
import os
import re
import sys
import time
import threading
import traceback
import urllib.parse
import urllib.request
import urllib.error
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TRACKER_URL = os.environ.get("TRACKER_URL", "http://127.0.0.1:7860").rstrip("/")
TRACKER_SECRET = os.environ.get("TRACKER_SECRET", "")
LISTEN_HOST = os.environ.get("LISTEN_HOST", "0.0.0.0")
LISTEN_PORT = int(os.environ.get("LISTEN_PORT", "7862"))
LISTEN_PORTS = [int(x) for x in (os.environ.get("LISTEN_PORTS") or str(LISTEN_PORT)).replace(" ", "").split(",") if x]
# App 二进制里被改写后的 API 基地址前缀（http://43.226.44.69/xl-gateway-1/api），进来后先剥掉它
BUILD_PREFIXES = ("/xl-gateway-1", "/xl-gw-x")
CLTC_KM = float(os.environ.get("TRACKER_CLTC_KM", "403"))
BATTERY_KWH = float(os.environ.get("TRACKER_BATTERY_KWH", "41.3"))
CACHE_TTL = float(os.environ.get("CACHE_TTL", "20"))
DEBUG = os.environ.get("GATEWAY_DEBUG", "1") == "1"

# 行程状态数值枚举：iOS TripRecordStatus { driving, parked, completed } -> 0,1,2
STATUS_COMPLETED = int(os.environ.get("TRIP_STATUS_COMPLETED", "2"))

_lock = threading.Lock()
_cache = {"trips": (0.0, None), "tracks": {}, "status": (0.0, None)}

FAR_FUTURE_MS = 4102444800000  # 2100-01-01


def log(*a):
    if DEBUG:
        try:
            sys.stderr.write("[gw %s] %s\n" % (time.strftime("%H:%M:%S"), " ".join(str(x) for x in a)))
            sys.stderr.flush()
        except Exception:
            pass


def http_get(path, params=None, timeout=15):
    url = TRACKER_URL + path
    if params:
        url += "?" + urllib.parse.urlencode({k: v for k, v in params.items() if v is not None})
    req = urllib.request.Request(url, headers={"X-Tracker-Secret": TRACKER_SECRET, "Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8", "replace"))


def http_delete(path, timeout=15):
    req = urllib.request.Request(TRACKER_URL + path, method="DELETE", headers={"X-Tracker-Secret": TRACKER_SECRET})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.status


def now_ms():
    return int(time.time() * 1000)


def _num(v, default=0.0):
    try:
        if v is None:
            return default
        return float(v)
    except Exception:
        return default


def _int(v, default=0):
    try:
        if v is None:
            return default
        return int(round(float(v)))
    except Exception:
        return default


def trip_range_km(soc):
    try:
        return round(float(soc) * CLTC_KM / 100.0, 2)
    except Exception:
        return 0.0


# ---------------------------------------------------------------------------
# 上游数据
# ---------------------------------------------------------------------------

class StatusData(object):
    def __init__(self, raw=None):
        self.raw = raw or {}
        self.live = self.raw.get("live_vehicle") or {}
        self.session = self.raw.get("session") or {}
        self.poller = self.raw.get("poller") or {}

    @classmethod
    def load(cls):
        now = time.time()
        with _lock:
            if _cache["status"][1] is not None and now - _cache["status"][0] < 8:
                return _cache["status"][1]
        raw = {}
        try:
            raw = http_get("/api/status", timeout=10)
        except Exception as e:
            log("fetch status failed:", e)
        sd = StatusData(raw)
        with _lock:
            _cache["status"] = (now, sd)
        return sd


class TrackerData(object):
    def __init__(self):
        self.trips = []
        self.tracks = {}
        self.live = None

    @classmethod
    def load(cls, max_trips=100):
        now = time.time()
        with _lock:
            if _cache["trips"][1] is not None and now - _cache["trips"][0] < CACHE_TTL:
                d = _cache["trips"][1]
            else:
                d = TrackerData()
                try:
                    j = http_get("/api/trips", {"limit": max_trips})
                    d.trips = j.get("trips") or []
                    d.live = j.get("live_vehicle")
                except Exception as e:
                    log("fetch trips failed:", e)
                old = _cache["tracks"]
                newtracks = {}
                for t in d.trips:
                    tid = t.get("id")
                    hit = old.get(tid)
                    if hit and now - hit[0] < CACHE_TTL:
                        newtracks[tid] = hit
                        continue
                    try:
                        tr = http_get("/api/tracks", {"trip_id": tid})
                        newtracks[tid] = (now, tr.get("points") or [])
                    except Exception as e:
                        log("fetch tracks failed", tid, e)
                _cache["tracks"] = newtracks
                _cache["trips"] = (now, d)
            d.tracks = {tid: v[1] for tid, v in _cache["tracks"].items()}
            return d


# ---------------------------------------------------------------------------
# 数据翻译
# ---------------------------------------------------------------------------

def pick_vin(data, status):
    if data and data.trips:
        for t in data.trips:
            if t.get("vin"):
                return t["vin"]
    masked = (status.session.get("vin_masked") or "") if status else ""
    return masked or "LRV0000000000000"


def account_vehicle(vin, car_type="T03"):
    return {
        "id": vin,
        "vin": vin,
        "displayName": "我的零跑",
        "carType": car_type or "T03",
        "role": "owner",
        "plateNumber": "",
        "subscription": {"expiresAtMs": FAR_FUTURE_MS, "active": True, "permanent": True},
        "subscriptionActive": True,
        "subscriptionExpiresAtMs": FAR_FUTURE_MS,
        "subscriptionPermanent": True,
        "abilities": [],
        "rights": [],
        "rightsKnown": True,
        "funcConfig": {},
        "route": {},
    }


def vehicle_info(status, vin):
    lv = status.live if status else {}
    soc = _int(lv.get("soc"))
    cltc = trip_range_km(soc)
    est = _num(lv.get("remaining_range_km"), cltc) or cltc
    tires = lv.get("tires_kpa") or {}
    charge_state = _int(lv.get("charge_state"))
    od = lv.get("open_doors") or []
    ow = lv.get("open_windows") or []
    remain = lv.get("charge_remain_min")
    charge_power = lv.get("charging_power_kw")
    plug = bool(charge_power is not None and _num(charge_power) > 0) or charge_state == 1
    info = {
        "vin": vin,
        "latitude": _num(lv.get("lat")),
        "longitude": _num(lv.get("lon")),
        "longtitude": _num(lv.get("lon")),
        "soc": soc,
        "reportedSoc": soc,
        "quickChgLeftTime": _int(remain),
        "slowChgLeftTime": _int(remain),
        "chgStatus": charge_state,
        "chgPlugStatus": 1 if plug else 0,
        "batteryHeatStatus": 0,
        "doorStsFrontLeft": 1 if "lf" in od else 0,
        "doorStsFrontRight": 1 if "rf" in od else 0,
        "doorStsRearLeft": 1 if "lr" in od else 0,
        "doorStsRearRight": 1 if "rr" in od else 0,
        "mainLockStatus": 1 if lv.get("locked") else 0,
        "trunkLockStatus": 1 if lv.get("trunk_locked", True) else 0,
        "trunkOpenState": 1 if "trunk" in od else 0,
        "doorsLockStatus": 1 if lv.get("locked") else 0,
        "lfWindowOpen": 1 if "lf" in ow else 0,
        "rfWindowOpen": 1 if "rf" in ow else 0,
        "lrWindowOpen": 1 if "lr" in ow else 0,
        "rrWindowOpen": 1 if "rr" in ow else 0,
        "topWindowOpen": 1 if "top" in ow else 0,
        "lfTirePresure": _num(tires.get("lf")),
        "rfTirePresure": _num(tires.get("rf")),
        "lrTirePresure": _num(tires.get("lr")),
        "rrTirePresure": _num(tires.get("rr")),
        "acStatus": 1 if lv.get("ac_on") else 0,
        "temperatureInCar": _num(lv.get("interior_temp_c")),
        "outdoorTemperatureC": 0.0,
        "acSetTemperatureC": _num(lv.get("ac_target_temp_c")),
        "acFanLevel": 0,
        "acActualFanLevel": 0,
        "acAutomatic": False,
        "acThermalMode": 0,
        "acRecirculationOn": False,
        "quickcoolACStatus": 0,
        "quickheatACStatus": 0,
        "defrostStatus": 0,
        "lowlightStatus": 0,
        "highlightStatus": 0,
        "keyStatus": 0,
        "totalMileage": _num(lv.get("mileage_km")),
        "acOnMile": 0.0,
        "acOffMile": 0.0,
        "motionGear": str(lv.get("gear") if lv.get("gear") is not None else "2"),
        "motionSpeedKmh": _num(lv.get("speed_kmh")),
        "motionMeasuredAt": _int(lv.get("ts_ms")),
        "batteryReadings": [],
        "vehicleChargeState": charge_state,
        "chargePlugConnected": plug,
        "electricRangeDynamicKm": est,
        "estimatedRangeKm": est,
        "cltcRangeKm": cltc,
        "combinedRangeDynamicKm": est,
        "combinedRangeStandardKm": cltc,
        "fuelRangeDynamicKm": 0.0,
        "fuelRangeStandardKm": 0.0,
        "sentryStatus": 1 if lv.get("sentry_mode") else 0,
        "sunshadeStatus": 0,
        "mirrorHeatingLevel": 0,
        "steeringHeatingLevel": 0,
        "driverSeatHeatingLevel": 0,
        "passengerSeatHeatingLevel": 0,
        "seatLevels": [],
        "fuelPercent": _num(lv.get("fuel_soc")),
        "gear": str(lv.get("gear") if lv.get("gear") is not None else "2"),
        "speedKmh": _num(lv.get("speed_kmh")),
        "lockStatus": 1 if lv.get("locked") else 0,
        "hasAcOnMilePayload": True,
        "hasAcOffMilePayload": True,
    }
    return info


def realtime_status(status):
    lv = status.live if status else {}
    soc = _int(lv.get("soc"))
    return {
        "active": False,
        "clientChargeID": None,
        "clientChargeId": None,
        "startTimeMs": 0,
        "endTimeMs": 0,
        "soc": soc,
        "remainingRangeKm": _num(lv.get("remaining_range_km"), trip_range_km(soc)),
        "addedRangeKm": 0.0,
        "chargedEnergyKwh": 0.0,
        "powerKw": _num(lv.get("charging_power_kw")),
        "signedPowerKw": _num(lv.get("charging_power_kw")),
        "measuredAtMs": _int(lv.get("ts_ms")),
        "receivedAtMs": _int(lv.get("received_at_ms")),
        "cloudStatus": "synced",
        "recordObservedAtMs": _int(lv.get("ts_ms")),
        "vehicleChargeState": _int(lv.get("charge_state")),
        "plugConnected": False,
        "vehicleMoving": bool(lv.get("is_driving")),
        "remainingChargeMinutes": _int(lv.get("charge_remain_min")),
        "fastCharging": bool(lv.get("is_fast_charge")),
    }


def client_trip_id(trip):
    return "t%d" % _int(trip.get("id"))


def parse_client_trip_id(rid):
    m = re.match(r"^t(\d+)$", rid or "")
    return int(m.group(1)) if m else None


def trip_points(data, trip):
    return data.tracks.get(trip.get("id"), [])


def _dual(d, camel, snake, val):
    d[camel] = val
    d[snake] = val


def build_range_breakdown(sr, er):
    return {
        "cltcElectricStartKm": sr, "cltc_electric_start_km": sr,
        "cltcElectricEndKm": er, "cltc_electric_end_km": er,
        "cltcFuelStartKm": 0.0, "cltc_fuel_start_km": 0.0,
        "cltcFuelEndKm": 0.0, "cltc_fuel_end_km": 0.0,
        "cltcCombinedStartKm": sr, "cltc_combined_start_km": sr,
        "cltcCombinedEndKm": er, "cltc_combined_end_km": er,
        "estimatedCombinedStartKm": sr, "estimated_combined_start_km": sr,
        "estimatedCombinedEndKm": er, "estimated_combined_end_km": er,
        "estimatedElectricStartKm": sr, "estimated_electric_start_km": sr,
        "estimatedElectricEndKm": er, "estimated_electric_end_km": er,
        "estimatedFuelStartKm": 0.0, "estimated_fuel_start_km": 0.0,
        "estimatedFuelEndKm": 0.0, "estimated_fuel_end_km": 0.0,
    }


def build_climate_summary(ac_ms, start_temp, end_temp):
    return {
        "acOnDurationMs": ac_ms, "ac_on_duration_ms": ac_ms,
        "startCabinTempC": start_temp, "start_cabin_temp_c": start_temp,
        "endCabinTempC": end_temp, "end_cabin_temp_c": end_temp,
    }


def build_vehicle_spec():
    core = {
        "powertrain": "bev",
        "batteryKwh": BATTERY_KWH, "battery_kwh": BATTERY_KWH,
        "cltcKm": CLTC_KM, "cltc_km": CLTC_KM,
    }
    out = dict(core)
    # 兼容外层再包一层 spec / vehicleSpec 的解析方式（多余键会被 Decodable 忽略）
    out["spec"] = dict(core)
    out["vehicleSpec"] = dict(core)
    out["vehicle_spec"] = dict(core)
    return out


def build_trip_item(data, t):
    vin = t.get("vin") or ""
    st = _int(t.get("start_time_ms"))
    et = _int(t.get("end_time_ms")) or st
    dur = max(0, et - st)
    start_soc = _int(t.get("start_soc"))
    end_soc = _int(t.get("end_soc"))
    ec_sum = max(0.0, _num(t.get("driver_ec_kwh")) + _num(t.get("ac_ec_kwh")) + _num(t.get("other_ec_kwh")))
    dist = _num(t.get("distance_km"))
    sr = trip_range_km(start_soc)
    er = trip_range_km(end_soc)
    pts = trip_points(data, t)

    ac_ms = 0
    last_thermal = None
    start_temp = None
    end_temp = None
    # 用点位电压×电流做梯形积分：服务器还没算出能耗字段（driver_ec_kwh 等为空）时兜底，
    # 同时用负功率段估算能量回收。
    trap_kwh = 0.0
    regen_kwh = 0.0
    last_ts = None
    last_pw = None
    for p in pts:
        ts = _int(p.get("ts_ms"))
        pw = None
        if p.get("voltage_v") is not None and p.get("current_a") is not None:
            pw = _num(p.get("voltage_v")) * _num(p.get("current_a")) / 1000.0
        if last_pw is not None and pw is not None and last_ts is not None:
            dt = (ts - last_ts) / 1000.0
            if 0 < dt <= 300:
                seg = (last_pw + pw) / 2.0 * dt / 3600.0
                if seg >= 0:
                    trap_kwh += seg
                else:
                    regen_kwh += -seg
        last_ts, last_pw = ts, pw
        if start_temp is None and p.get("interior_temp_c") is not None:
            start_temp = _num(p.get("interior_temp_c"))
        if p.get("interior_temp_c") is not None:
            end_temp = _num(p.get("interior_temp_c"))
        if p.get("thermal_active"):
            if last_thermal is not None and 0 < ts - last_thermal <= 600000:
                ac_ms += ts - last_thermal
            last_thermal = ts
        else:
            last_thermal = None
    if start_temp is None:
        start_temp = 0.0
    if end_temp is None:
        end_temp = start_temp

    if ec_sum > 0.02:
        consumed = round(ec_sum, 3)
    elif trap_kwh > 0.02:
        consumed = round(trap_kwh, 3)
    else:
        consumed = 0.0
    recovered = round(regen_kwh, 3) if regen_kwh > 0.005 else 0.0
    avg100 = round(consumed / dist * 100.0, 2) if dist > 0.001 else 0.0

    pts_count = _int(t.get("point_count"), len(pts))
    max_speed = _num(t.get("max_speed_kmh"))
    cid = client_trip_id(t)
    item = {
        "client_trip_id": cid,
        "clientTripId": cid,
        "clientTripID": cid,
        "id": cid,
        "vin": vin,
        "status": STATUS_COMPLETED,
        "start_time_ms": st,
        "end_time_ms": et,
        "start_at_ms": st,
        "end_at_ms": et,
        "start_lat": _num(t.get("start_lat")),
        "start_lon": _num(t.get("start_lon")),
        "end_lat": _num(t.get("end_lat")),
        "end_lon": _num(t.get("end_lon")),
        "distance_km": dist,
        "driving_duration_ms": dur,
        "duration_ms": dur,
        "recovered_energy_kwh": recovered,
        "recovered_kwh": recovered,
        "energy_summary_complete": bool(pts),
        "energy_summary_version": 1,
        "energy_consumed_kwh": consumed,
        "consumed_kwh": consumed,
        "energy_kwh": consumed,
        "parked_energy_kwh": 0.0,
        "avg_energy_per_100_km": avg100,
        "max_speed": _int(max_speed),
        "max_speed_kmh": max_speed,
        "start_soc": start_soc,
        "end_soc": end_soc,
        "start_range_km": sr,
        "end_range_km": er,
        "start_cltc_range_km": sr,
        "end_cltc_range_km": er,
        "points_count": pts_count,
        "coverage": 1.0,
        "sampling_coverage": 1.0,
        "cloud_status": "synced",
        "net_energy_kwh": consumed,
        "observed_energy_kwh": consumed,
        "observed_discharged_energy_kwh": consumed,
        "driving_speed_avg": round(dist / (dur / 3600000.0), 2) if dur > 0 and dist > 0 else 0.0,
        "range_breakdown": build_range_breakdown(sr, er),
        "climate_summary": build_climate_summary(ac_ms, start_temp, end_temp),
        "vehicle_spec": build_vehicle_spec(),
        "cost": None,
        # camel 镜像
        "pointsCount": pts_count,
        "startSoc": start_soc,
        "endSoc": end_soc,
        "distanceKm": dist,
        "startTimeMs": st,
        "endTimeMs": et,
        "maxSpeed": _int(max_speed),
        "avgEnergyPer100Km": avg100,
        "energyConsumedKwh": consumed,
        "recoveredEnergyKwh": recovered,
        "startRangeKm": sr,
        "endRangeKm": er,
        "startCltcRangeKm": sr,
        "endCltcRangeKm": er,
    }
    return item


def build_point_item(data, trip, p):
    vin = trip.get("vin") or ""
    cid = client_trip_id(trip)
    ts = _int(p.get("ts_ms"))
    soc = _int(p.get("soc"))
    cltc = trip_range_km(soc)
    base_mi = _num(trip.get("start_mileage"))
    mi = _num(p.get("mileage_km"))
    dist = max(0.0, round(mi - base_mi, 3)) if mi else 0.0
    power = 0.0
    if p.get("voltage_v") is not None and p.get("current_a") is not None:
        power = round(_num(p.get("voltage_v")) * _num(p.get("current_a")) / 1000.0, 3)
    spd = _num(p.get("speed_kmh"))
    item = {
        "client_trip_id": cid,
        "clientTripId": cid,
        "clientTripID": cid,
        "vin": vin,
        "timestamp_ms": ts,
        "time_ms": ts,
        "timeMs": ts,
        "timestampMs": ts,
        "lat": _num(p.get("lat")),
        "lon": _num(p.get("lon")),
        "speed": spd,
        "speed_kmh": spd,
        "speedKmh": spd,
        "power_kw": power,
        "powerKw": power,
        "trip_distance_km": dist,
        "tripDistanceKm": dist,
        "soc": soc,
        "remaining_range_km": cltc,
        "remainingRangeKm": cltc,
        "cltc_range_km": cltc,
        "cltcRangeKm": cltc,
        "fuel_cltc_range_km": 0.0,
        "fuelCltcRangeKm": 0.0,
        "combined_cltc_range_km": cltc,
        "combinedCltcRangeKm": cltc,
        "combined_range_km": cltc,
        "combinedRangeKm": cltc,
        "break_before": False,
        "breakBefore": False,
        "ready": True,
        "gear": str(p.get("gear")) if p.get("gear") is not None else "",
    }
    return item


def build_trip_summary(data, t, include_points=False):
    item = build_trip_item(data, t)
    pts = trip_points(data, t)
    item.update({
        "start_coordinate": {"latitude": item["start_lat"], "longitude": item["start_lon"]},
        "end_coordinate": {"latitude": item["end_lat"], "longitude": item["end_lon"]},
        "preview_start_address": None,
        "preview_end_address": None,
        "start_address": None,
        "end_address": None,
        "start_address_format_version": 0,
        "end_address_format_version": 0,
        "merge_metrics": None,
        "is_hidden_from_history": False,
        "hidden_reason": None,
        "hidden_at": None,
        "last_observed_at_ms": item["end_time_ms"],
        "created_at_ms": _int(t.get("created_at_ms")),
        "updated_at_ms": _int(t.get("updated_at_ms")),
        "point_count": len(pts),
    })
    if include_points:
        item["points"] = [build_point_item(data, t, p) for p in pts]
    return item


def build_trip_statistics(data):
    trips = data.trips
    total_dist = round(sum(_num(t.get("distance_km")) for t in trips), 2)
    total_energy = round(sum(_num(t.get("driver_ec_kwh")) + _num(t.get("ac_ec_kwh")) + _num(t.get("other_ec_kwh")) for t in trips), 3)
    total_dur = sum(max(0, _int(t.get("end_time_ms")) - _int(t.get("start_time_ms"))) for t in trips)
    days = set()
    for t in trips:
        st = _int(t.get("start_time_ms"))
        if st:
            days.add(time.strftime("%Y-%m-%d", time.localtime(st / 1000.0)))
    out = {
        "totalDistanceKm": total_dist,
        "averageDistanceKm": round(total_dist / len(trips), 2) if trips else 0.0,
        "totalDurationMs": total_dur,
        "totalEnergyKwh": total_energy,
        "totalRecoveredEnergyKwh": 0.0,
        "netEnergyKwh": total_energy,
        "activeDayCount": len(days),
        "averageEnergyPer100Km": round(total_energy / total_dist * 100.0, 2) if total_dist > 0.001 else 0.0,
        "averageSpeedKmh": round(total_dist / (total_dur / 3600000.0), 2) if total_dur > 0 else 0.0,
        "maxSpeedKmh": max([_num(t.get("max_speed_kmh")) for t in trips] or [0.0]),
        "tripCount": len(trips),
        "totalSocDrop": sum(max(0, _int(t.get("start_soc")) - _int(t.get("end_soc"))) for t in trips),
        "totalRangeDropKm": round(sum(max(0.0, trip_range_km(_int(t.get("start_soc"))) - trip_range_km(_int(t.get("end_soc")))) for t in trips), 2),
        "items": [],
    }
    return out


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------

class Handler(BaseHTTPRequestHandler):
    server_version = "XLGateway/2.0"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        log("%s %s" % (self.address_string(), fmt % args))

    def _send(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        try:
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Access-Control-Allow-Origin", "*")
            self.end_headers()
            self.wfile.write(body)
        except Exception:
            pass

    def _ok(self, data, code=200):
        self._send(200, {"code": code, "message": "ok", "data": data})

    def _err(self, http_status, code, message):
        self._send(http_status, {"error": {"code": code, "message": message, "details": {}}})

    def _read_body(self):
        try:
            n = int(self.headers.get("Content-Length") or 0)
        except Exception:
            n = 0
        return self.rfile.read(n) if n > 0 else b""

    def _route(self, method):
        u = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(u.query)
        path = u.path
        body = self._read_body() if method in ("POST", "PUT", "PATCH") else b""
        ua = self.headers.get("User-Agent") or ""
        is_ios = ("CFNetwork" in ua) or ("Darwin" in ua) or ("leapmotor" in ua.lower() and "okhttp" not in ua.lower()) or ("iPhone" in ua) or ("iPad" in ua)
        if path.rstrip("/") in ("/healthz", "/health", "/api/healthz") or path.startswith("/xl-gateway-1/health"):
            return self._send(200, {"status": "ok", "service": "xl-gateway", "version": 3, "upstream": TRACKER_URL, "ports": LISTEN_PORTS})

        p = path
        for pre in BUILD_PREFIXES:
            if p == pre or p.startswith(pre + "/"):
                p = p[len(pre):] or "/"
                break
        # 兼容拼接产生的双斜杠
        p = re.sub(r"/{2,}", "/", p)
        if p.startswith("/api/"):
            p = p[4:]
        elif p == "/api":
            p = "/"
        parts = [x for x in p.split("/") if x]
        log(method, path, "ua=ios" if is_ios else "ua=other", "->", parts, dict((k, v[0]) for k, v in q.items()))

        def qp(name, default=None):
            v = q.get(name)
            return v[0] if v else default

        try:
            sd = StatusData.load()
            data = TrackerData.load()
            vin = pick_vin(data, sd)
            car_type = (sd.session.get("car_type") or "T03")

            # ---------------- 鉴权 ----------------
            if parts[:2] == ["v1", "auth"]:
                action = parts[2] if len(parts) > 2 else ""
                if action == "logout":
                    return self._ok({"ok": True})
                if action in ("review/send", "sms/send") or action == "send":
                    return self._ok({"ok": True, "sent": True})
                if action in ("provider-session", "review/login", "sms/login", "login"):
                    payload = {
                        "vin": vin,
                        "token": "xlgw-%d" % now_ms(),
                        "info": vehicle_info(sd, vin),
                        "user": {"no": "1", "userName": "车主", "headUrl": "", "realPhone": "", "plateLicenseNo": ""},
                        "isDebug": True,
                        "vehicles": [account_vehicle(vin, car_type)],
                    }
                    return self._ok(payload)
                return self._ok({"ok": True})

            # ---------------- 车辆列表 ----------------
            if parts in (["v1", "vehicles"], ["vehicles"]):
                veh = account_vehicle(vin, car_type)
                if is_ios:
                    # iOS 端 data 直接是 [LeapAccountVehicle]
                    return self._ok([veh])
                return self._ok({"vehicles": [veh], "vin": vin, "info": vehicle_info(sd, vin),
                                 "user": {"no": "1", "userName": "车主", "headUrl": "", "realPhone": "", "plateLicenseNo": ""}})

            if parts[:2] == ["v1", "vehicle-specs"]:
                return self._ok({"items": [], "specs": [], "count": 0})
            if parts[:2] == ["v1", "tariff"]:
                if len(parts) > 2 and parts[2] == "presets":
                    return self._ok({"items": [], "presets": [], "count": 0})
                return self._ok({"items": []})
            if parts[:2] == ["v1", "fuel"]:
                return self._ok({"items": [], "prices": []})
            if parts[:2] == ["v1", "settings"]:
                return self._ok({"hideAddresses": False})
            if parts[:2] == ["v1", "account"]:
                return self._ok({"ok": True})
            if parts[:2] == ["v1", "push"]:
                return self._ok({"ok": True})
            if parts[:2] == ["v1", "community"]:
                return self._ok({"ok": True, "count": 0})
            if parts[:2] == ["v1", "games"]:
                return self._ok({"ok": True})
            if parts[:2] == ["announcements", "latest"] or parts[:2] == ["v1", "announcements"] or parts[:2] == ["v1", "version"] or parts[:2] == ["version"]:
                # 原服务端结构：{"code":200,"data":{"announcement":{"id":...,"content":...}}}；无公告时为 null
                return self._send(200, {"code": 200, "data": {"announcement": None, "items": [], "latest": None, "ok": True}})

            # ---------------- /v1/vehicles/{vid}/... ----------------
            if len(parts) >= 4 and parts[:2] == ["v1", "vehicles"]:
                vid = parts[2]
                sub = parts[3:]
                head = sub[0]

                if head == "snapshot":
                    return self._ok(vehicle_info(sd, vin))
                if head == "live":
                    out = realtime_status(sd)
                    out["info"] = vehicle_info(sd, vin)
                    return self._ok(out)
                if head == "collector-status":
                    lv = sd.live
                    last = _int(lv.get("received_at_ms")) or now_ms()
                    return self._ok({
                        "enabled": True, "canManageRecording": True, "desiredIntervalSeconds": 90,
                        "effectiveIntervalSeconds": 90, "lastObservedAtMs": last, "lastPersistedAtMs": last,
                        "dataAgeSeconds": max(0, int((now_ms() - last) / 1000)), "lastError": "",
                        "budgetBlockedUntilMs": 0, "deferReason": "",
                    })
                if head == "subscription":
                    if len(sub) >= 2 and sub[1] == "plans":
                        return self._ok({"items": [], "plans": []})
                    if len(sub) >= 2 and sub[1] == "orders":
                        return self._ok({"items": [], "orders": []})
                    return self._ok({"vin": vin, "expiresAtMs": FAR_FUTURE_MS, "serverTimeMs": now_ms(),
                                     "active": True, "remainingDays": 3650, "permanent": True})
                if head == "spec":
                    return self._ok(build_vehicle_spec())
                if head == "vehicle-spec":
                    return self._ok(build_vehicle_spec())
                if head == "tariff":
                    if method == "PUT" or method == "POST":
                        return self._ok({"ok": True})
                    return self._ok({"vehicleId": vin, "configured": False, "mode": "flat", "flatPrice": 0.6,
                                     "provinceCode": "", "defaultPlan": None, "seasonalPlans": [],
                                     "publicPricing": None, "recalculatedCharges": 0})
                if head == "battery-health":
                    return self._ok({
                        "vin": vin,
                        "status": "unavailable",
                        "healthPercent": None,
                        "sampleCount": 0,
                        "latestChargeAtMs": 0,
                        "latestChargeId": None,
                        "algorithmVersion": None,
                        "eligibleCount": 0,
                        "estimatedCapacityKwh": None,
                        "nominalCapacityKwh": BATTERY_KWH,
                        "minimumSocGain": 0,
                        "items": [], "points": [], "samples": [],
                    })
                if head == "maintenance":
                    return self._ok({"settings": None, "records": [], "calibrations": [], "preferences": [], "items": []})
                if head == "charge-notifications":
                    return self._ok({"enabled": False, "items": [], "notifications": []})
                if head == "recording":
                    if method in ("PUT", "POST"):
                        return self._ok({"enabled": True})
                    return self._ok({"enabled": True})
                if head == "wallet":
                    return self._ok({"balanceCents": 0, "items": [], "orders": []})
                if head == "referral":
                    if len(sub) >= 2 and sub[1] == "redeem":
                        return self._ok({"ok": True, "bonusDays": 0})
                    return self._ok({"inviteCode": "XLOCAL", "hasRedeemed": False, "bonusDays": 0,
                                     "subscriptionExpiresAtMs": FAR_FUTURE_MS, "subscriptionActive": True,
                                     "subscriptionPermanent": True, "referral": None, "items": []})
                if head == "charge-mileage-baseline":
                    return self._ok({"vin": vin, "baselineKm": 0.0, "totalMileageKm": _num(sd.live.get("mileage_km"))})
                if head == "actions":
                    return self._ok({"ok": True, "accepted": True})
                if head == "activity":
                    return self._ok({"items": [], "activities": [], "count": 0})
                if head == "credentials":
                    return self._ok({"ok": True, "valid": True, "items": []})
                if head == "history-merges":
                    if method == "POST":
                        return self._send(200, {"code": 200, "message": "ok", "data": {"ok": True, "id": "m-%d" % now_ms(), "items": [], "recordIds": [], "record_ids": []}})
                    if method == "DELETE":
                        return self._ok({"ok": True})
                    # App（iOS/Android）历史列表直接走 GET /history-merges?kind=trip|charge，
                    # data 为数组：[{id, record, members}]，record 为行程/充电记录本身，members 为被合并的成员。
                    kind = (qp("kind") or "trip").lower()
                    entries = []
                    if kind == "trip":
                        for t in data.trips:
                            item = build_trip_summary(data, t, include_points=False)
                            cid = client_trip_id(t)
                            entries.append({
                                "id": "merge-" + cid,
                                "clientId": cid,
                                "client_id": cid,
                                "kind": "trip",
                                "vin": item.get("vin") or vin,
                                "record": item,
                                "members": [],
                                "recordIds": [cid],
                                "record_ids": [cid],
                                "recordIDs": [cid],
                                "createdAtMs": item.get("created_at_ms") or item.get("end_time_ms"),
                                "updatedAtMs": item.get("updated_at_ms") or item.get("end_time_ms"),
                                "created_at_ms": item.get("created_at_ms") or item.get("end_time_ms"),
                                "updated_at_ms": item.get("updated_at_ms") or item.get("end_time_ms"),
                            })
                    # kind=charge：轨迹服务端没有充电历史数据，返回空数组
                    return self._ok(entries)

                # ---------------- 行程 ----------------
                if head in ("trips", "records"):
                    rest = sub[1:]
                    if not rest:
                        if method == "DELETE":
                            return self._err(405, "method_not_allowed", "method not allowed")
                        return self._trips_list(data, qp)

                    if rest[0] == "deletions":
                        return self._ok({"items": [], "deletions": [], "records": [], "next_cursor": None,
                                         "nextCursor": None, "has_more": False, "hasMore": False, "count": 0})
                    if rest[0] == "statistics":
                        return self._ok(build_trip_statistics(data))

                    cid = rest[0]
                    tid = parse_client_trip_id(cid)
                    trip = next((t for t in data.trips if _int(t.get("id")) == tid), None)
                    if len(rest) >= 2 and rest[1] == "points":
                        if not trip:
                            return self._ok({"vin": vin, "client_trip_id": cid, "clientTripID": cid,
                                             "count": 0, "next_timestamp": 0, "nextTimestamp": 0,
                                             "has_more": False, "hasMore": False, "points": [], "items": []})
                        pts = [build_point_item(data, trip, p) for p in trip_points(data, trip)]
                        lim = _int(qp("limit"), 2000) or 2000
                        pts = pts[:lim]
                        nt = _int(pts[-1]["timestamp_ms"]) if pts else 0
                        return self._ok({
                            "vin": vin, "client_trip_id": cid, "clientTripID": cid,
                            "count": len(pts), "next_timestamp": nt, "nextTimestamp": nt,
                            "has_more": False, "hasMore": False, "points": pts, "items": pts,
                        })
                    if len(rest) >= 2 and rest[1] == "finish":
                        if not trip:
                            return self._ok({"ok": True})
                        return self._ok(build_trip_item(data, trip))
                    if method == "DELETE":
                        if trip:
                            try:
                                http_delete("/api/trips/%d" % _int(trip.get("id")))
                                _cache["trips"] = (0.0, None)
                            except Exception as e:
                                log("delete trip failed", e)
                        return self._ok({"ok": True, "deleted": cid})
                    if not trip:
                        return self._err(404, "record_not_found", "record not found")
                    inc = str(qp("includePoints", "true")).lower() != "false"
                    return self._ok(build_trip_summary(data, trip, include_points=inc))

                # ---------------- 充电 ----------------
                if head == "charges":
                    rest = sub[1:]
                    if not rest:
                        return self._ok({
                            "vin": vin, "upserts": [], "items": [], "records": [], "deletes": [],
                            "next_cursor": None, "nextCursor": None, "has_more": False, "hasMore": False,
                            "server_time_ms": now_ms(), "serverTimeMs": now_ms(),
                            "schema_version": 1, "schemaVersion": 1, "count": 0,
                        })
                    if rest[0] == "costs" and len(rest) >= 2 and rest[1] == "batch":
                        return self._ok({"items": [], "updated": 0})
                    if len(rest) >= 2 and rest[1] == "points":
                        return self._ok({"vin": vin, "client_charge_id": rest[0], "clientChargeID": rest[0],
                                         "count": 0, "next_timestamp": 0, "nextTimestamp": 0,
                                         "has_more": False, "hasMore": False, "points": [], "items": []})
                    if len(rest) == 1:
                        if method == "DELETE":
                            return self._ok({"ok": True})
                        if rest[0] == "costs":
                            return self._ok({"items": [], "updated": 0})
                        return self._err(404, "record_not_found", "record not found")
                    return self._ok({"ok": True})

                log("UNKNOWN", method, path)
                return self._ok({})

            # ---------------- 兼容旧路径（无 /v1/vehicles/{vid} 前缀） ----------------
            legacy = parts[1:] if parts and parts[0] == "v1" else parts
            if legacy and legacy[0] == "records":
                return self._trips_list(data, qp)
            if legacy and legacy[0] == "points":
                lim = _int(qp("limit"), 2000) or 2000
                pts = []
                for t in data.trips:
                    for p in trip_points(data, t):
                        pts.append(build_point_item(data, t, p))
                        if len(pts) >= lim:
                            break
                    if len(pts) >= lim:
                        break
                nt = _int(pts[-1]["timestamp_ms"]) if pts else 0
                return self._ok({"vin": vin, "count": len(pts), "next_timestamp": nt, "nextTimestamp": nt,
                                 "has_more": False, "hasMore": False, "points": pts, "items": pts, "tripPoints": pts})
            if legacy and legacy[0] == "charges":
                return self._ok({"vin": vin, "upserts": [], "items": [], "records": [], "deletes": [],
                                 "next_cursor": None, "nextCursor": None, "has_more": False, "hasMore": False,
                                 "server_time_ms": now_ms(), "serverTimeMs": now_ms(), "count": 0})

            log("UNKNOWN", method, path, "ua=" + ua[:60])
            return self._ok({})
        except Exception as e:
            log("ERR", traceback.format_exc())
            return self._err(500, "internal_error", str(e))

    def _trips_list(self, data, qp):
        vin = (data.trips[0].get("vin") if data.trips else "") or ""
        if not vin:
            vin = pick_vin(data, None)
        limit = _int(qp("limit"), 100) or 100
        since = qp("startMs")
        until = qp("endMs")
        status = qp("status")
        rows = []
        if status and status not in ("completed", "all", "active"):
            rows = []
        else:
            for t in data.trips:
                st = _int(t.get("start_time_ms"))
                if since and st < _int(since):
                    continue
                if until and st > _int(until):
                    continue
                rows.append(build_trip_item(data, t))
                if len(rows) >= limit:
                    break
        tnow = now_ms()
        return self._ok({
            "vin": vin,
            "upserts": rows,
            "items": rows,
            "records": rows,
            "deletes": [],
            "next_cursor": None,
            "nextCursor": None,
            "has_more": False,
            "hasMore": False,
            "server_time_ms": tnow,
            "serverTimeMs": tnow,
            "count": len(rows),
        })

    def do_GET(self):
        self._route("GET")

    def do_POST(self):
        self._route("POST")

    def do_PUT(self):
        self._route("PUT")

    def do_DELETE(self):
        self._route("DELETE")

    def do_PATCH(self):
        self._route("PATCH")

    def do_HEAD(self):
        self._send(200, {"code": 200})

    def do_OPTIONS(self):
        try:
            self.send_response(204)
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Access-Control-Allow-Headers", "*")
            self.send_header("Access-Control-Allow-Methods", "GET,POST,PUT,DELETE,OPTIONS")
            self.send_header("Content-Length", "0")
            self.end_headers()
        except Exception:
            pass


def _serve_port(port):
    srv = ThreadingHTTPServer((LISTEN_HOST, port), Handler)
    srv.daemon_threads = True
    log("listening on %s:%d" % (LISTEN_HOST, port))
    srv.serve_forever()


def main():
    log("starting gateway v3 listen=%s:%s upstream=%s cltc=%s battery=%s" % (LISTEN_HOST, ",".join(str(x) for x in LISTEN_PORTS), TRACKER_URL, CLTC_KM, BATTERY_KWH))
    threads = []
    for i, port in enumerate(LISTEN_PORTS):
        t = threading.Thread(target=_serve_port, args=(port,), name="listen-%d" % port)
        t.daemon = True
        t.start()
        threads.append(t)
    while True:
        time.sleep(3600)


if __name__ == "__main__":
    main()
