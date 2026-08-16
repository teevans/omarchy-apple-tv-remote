#!/usr/bin/env python3

"""Backend for the Omarchy Apple TV Remote plugin."""

from __future__ import annotations

import argparse
import asyncio
from ipaddress import IPv4Address, IPv4Interface
import json
import os
import re
import shlex
import socket
import sys
import time
from pathlib import Path
from typing import Any

from ifaddr import get_adapters
import pyatv
from pyatv import exceptions
from pyatv.conf import AppleTV as AppleTVConfig
from pyatv.conf import ManualService
from pyatv.const import InputAction, Protocol
from pyatv.interface import AppleTV, BaseConfig, DeviceListener, PairingHandler
from pyatv.protocols.companion.connection import CompanionConnection
from pyatv.storage.file_storage import FileStorage


REMOTE_ACTIONS = {
    "up": "up",
    "down": "down",
    "left": "left",
    "right": "right",
    "select": "select",
    "back": "menu",
    "tv": "home",
    "play-pause": "play_pause",
    "previous": "previous",
    "next": "next",
}


def emit(event: str, **values: Any) -> None:
    print(json.dumps({"event": event, **values}, separators=(",", ":")), flush=True)


class StaleSessionError(Exception):
    """The Apple TV replaced this controller's Companion session."""


def local_interface_for(host: str) -> str | None:
    """Return the directly connected interface containing an IPv4 host."""
    try:
        target = IPv4Address(host)
    except ValueError:
        return None

    for adapter in get_adapters():
        for address in adapter.ips:
            if not address.is_IPv4:
                continue
            interface = IPv4Interface(f"{address.ip}/{address.network_prefix}")
            if target in interface.network and target != interface.ip:
                return adapter.name
    return None


async def connect_companion_locally(self: CompanionConnection) -> None:
    """Keep local Apple TV traffic off overlapping VPN/exit-node routes."""
    interface = local_interface_for(self.host)
    if interface is None or not hasattr(socket, "SO_BINDTODEVICE"):
        await self.loop.create_connection(lambda: self, self.host, self.port)
        return

    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setblocking(False)
    try:
        sock.setsockopt(
            socket.SOL_SOCKET,
            socket.SO_BINDTODEVICE,
            interface.encode() + b"\0",
        )
        await self.loop.sock_connect(sock, (self.host, self.port))
        await self.loop.create_connection(lambda: self, sock=sock)
    except Exception:
        sock.close()
        raise


# Tailscale exit nodes install a high-priority routing table that can overlap
# the physical LAN. Companion has no public interface-binding option, so bind
# only directly connected Apple TV sockets to their matching local interface.
CompanionConnection.connect = connect_companion_locally


class ConnectionListener(DeviceListener):
    def __init__(self, session: "RemoteSession") -> None:
        self.session = session

    def connection_lost(self, exception: Exception) -> None:
        self.session.connected = False

    def connection_closed(self) -> None:
        self.session.connected = False


class RemoteSession:
    def __init__(self, host: str, name: str) -> None:
        self.default_host = host
        self.default_name = name
        self.host = host
        self.name = name
        self.identifier = ""
        self.loop = asyncio.get_running_loop()
        self.storage = FileStorage.default_storage(self.loop)
        self.config: BaseConfig | None = None
        self.atv: AppleTV | None = None
        self.connected = False
        self.discovered: dict[str, BaseConfig] = {}
        self.hostnames: dict[str, str] = {}
        self.pairing: PairingHandler | None = None
        self.pairing_config: BaseConfig | None = None

        state_home = Path(
            os.environ.get(
                "XDG_STATE_HOME",
                str(Path.home() / ".local" / "state"),
            )
        )
        self.state_path = state_home / "apple-tv-remote" / "devices.json"
        self.state: dict[str, Any] = {"selected": "", "devices": {}}

    def load_state(self) -> None:
        try:
            loaded = json.loads(self.state_path.read_text(encoding="utf-8"))
            if isinstance(loaded, dict) and isinstance(loaded.get("devices"), dict):
                self.state = loaded
        except (FileNotFoundError, json.JSONDecodeError, OSError):
            pass

        selected = str(self.state.get("selected", ""))
        device = self.state.get("devices", {}).get(selected, {})
        if isinstance(device, dict):
            self.host = str(device.get("host") or device.get("address") or self.host)
            self.name = str(device.get("name") or self.name)
            self.identifier = selected

    def save_state(self) -> None:
        self.state_path.parent.mkdir(parents=True, exist_ok=True)
        temporary = self.state_path.with_suffix(".tmp")
        temporary.write_text(
            json.dumps(self.state, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        temporary.chmod(0o600)
        os.replace(temporary, self.state_path)

    async def start(self) -> None:
        await self.storage.load()
        self.load_state()
        try:
            await self.connect()
        except Exception:
            if self.host == self.default_host and self.name == self.default_name:
                raise
            self.host = self.default_host
            self.name = self.default_name
            self.identifier = ""
            self.config = None
            await self.connect()

    async def resolve_host(self, host: str) -> str:
        try:
            socket.inet_aton(host)
            return host
        except OSError:
            addresses = await self.loop.getaddrinfo(
                host,
                None,
                family=socket.AF_INET,
                type=socket.SOCK_STREAM,
            )
            if not addresses:
                raise RuntimeError(f"could not resolve {host}")
            return str(addresses[0][4][0])

    async def discover_target(self, host: str, name: str = "") -> BaseConfig:
        address = await self.resolve_host(host)
        records = await self.avahi_records()
        for record in records.values():
            if record["address"] == address or (
                name and str(record["name"]).lower() == name.lower()
            ):
                return await self.config_from_record(record)

        devices = await pyatv.scan(
            self.loop,
            timeout=1,
            protocol=Protocol.Companion,
            hosts=[address],
            storage=self.storage,
        )
        matches = [device for device in devices if not name or device.name == name]
        if len(matches) == 1:
            return matches[0]
        if len(devices) == 1:
            return devices[0]
        if not devices:
            raise RuntimeError(f"could not find {name or 'Apple TV'} at {host}")
        raise RuntimeError(f"found multiple Apple TVs at {host}")

    async def connect(self) -> None:
        if self.connected and self.atv is not None:
            return

        await self.close_connection()
        if self.config is None:
            self.config = await self.discover_target(self.host, self.name)

        self.atv = await pyatv.connect(
            self.config,
            self.loop,
            protocol=Protocol.Companion,
            storage=self.storage,
        )
        self.atv.listener = ConnectionListener(self)
        self.connected = True
        self.host = str(self.config.address)
        self.name = self.config.name
        self.identifier = str(self.config.identifier or self.host)
        self.discovered[self.identifier] = self.config
        self.remember_device(self.config)

    async def close_connection(self) -> None:
        if self.atv is None:
            return

        remaining = self.atv.close()
        self.atv = None
        self.connected = False
        if remaining:
            try:
                await asyncio.wait_for(
                    asyncio.gather(*remaining, return_exceptions=True),
                    timeout=2,
                )
            except TimeoutError:
                pass

    async def close_pairing(self) -> None:
        if self.pairing is not None:
            await self.pairing.close()
        self.pairing = None
        self.pairing_config = None

    async def close(self) -> None:
        await self.close_pairing()
        await self.close_connection()
        await self.storage.save()

    @staticmethod
    def is_paired(config: BaseConfig) -> bool:
        service = config.get_service(Protocol.Companion)
        return bool(service and service.credentials)

    @staticmethod
    def safe_device(
        config: BaseConfig,
        *,
        hostname: str = "",
        online: bool = True,
    ) -> dict[str, Any]:
        identifier = str(config.identifier or config.address)
        return {
            "identifier": identifier,
            "name": config.name,
            "host": hostname or f"{config.name.replace(' ', '-')}.local",
            "address": str(config.address),
            "paired": RemoteSession.is_paired(config),
            "online": online,
        }

    def remember_device(self, config: BaseConfig) -> None:
        if not self.is_paired(config):
            return
        identifier = str(config.identifier or config.address)
        device = self.safe_device(
            config,
            hostname=self.hostnames.get(identifier, ""),
        )
        self.state.setdefault("devices", {})[device["identifier"]] = device
        self.state["selected"] = device["identifier"]
        self.save_state()

    @staticmethod
    def decode_avahi(value: str) -> str:
        return re.sub(
            r"\\(\d{3})",
            lambda match: chr(int(match.group(1), 10)),
            value,
        )

    async def avahi_records(self) -> dict[str, dict[str, Any]]:
        try:
            process = await asyncio.create_subprocess_exec(
                "avahi-browse",
                "-rtpk",
                "_companion-link._tcp",
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.DEVNULL,
            )
        except FileNotFoundError:
            return {}

        stdout, _ = await process.communicate()
        records: dict[str, dict[str, Any]] = {}
        for raw_line in stdout.decode(errors="replace").splitlines():
            fields = raw_line.split(";")
            if len(fields) < 10 or fields[0] != "=" or fields[2] != "IPv4":
                continue
            properties: dict[str, str] = {}
            for item in shlex.split(fields[9]):
                key, separator, value = item.partition("=")
                if separator:
                    properties[key.lower()] = value

            # Current Apple TVs advertise rpMac=2 (and some older units used 1).
            # Macs use 0 and usually omit rpMRtID; requiring a companion remote
            # identifier is enough to drop those.
            if properties.get("rpmac") not in {"1", "2"}:
                continue
            identifier = properties.get("rpmrtid", "")
            if not identifier:
                continue
            address = fields[7]
            records[identifier] = {
                "identifier": identifier,
                "name": self.decode_avahi(fields[3]),
                "host": self.decode_avahi(fields[6]),
                "address": address,
                "port": int(fields[8]),
                "properties": properties,
            }
        return records

    async def config_from_record(self, record: dict[str, Any]) -> BaseConfig:
        config = AppleTVConfig(
            IPv4Address(str(record["address"])),
            str(record["name"]),
        )
        config.add_service(
            ManualService(
                str(record["identifier"]),
                Protocol.Companion,
                int(record["port"]),
                record["properties"],
            )
        )
        settings = await self.storage.get_settings(config)
        config.apply(settings)
        identifier = str(record["identifier"])
        self.hostnames[identifier] = str(record["host"])
        return config

    async def scan_devices(self) -> list[dict[str, Any]]:
        records = await self.avahi_records()
        if records:
            configs = [
                await self.config_from_record(record)
                for record in records.values()
            ]
        else:
            configs = await pyatv.scan(
                self.loop,
                timeout=5,
                protocol=Protocol.Companion,
                storage=self.storage,
            )

        visible: dict[str, dict[str, Any]] = {}
        for config in configs:
            identifier = str(config.identifier or config.address)
            self.discovered[identifier] = config
            device = self.safe_device(
                config,
                hostname=self.hostnames.get(identifier, ""),
            )
            visible[identifier] = device
            if device["paired"]:
                self.state.setdefault("devices", {})[identifier] = device

        for identifier, stored in self.state.get("devices", {}).items():
            if identifier not in visible and isinstance(stored, dict):
                visible[identifier] = {
                    **stored,
                    "identifier": identifier,
                    "paired": True,
                    "online": False,
                }

        self.save_state()
        return sorted(
            visible.values(),
            key=lambda device: (
                not bool(device.get("paired")),
                not bool(device.get("online")),
                str(device.get("name", "")).lower(),
            ),
        )

    def active_device(self) -> dict[str, str]:
        return {
            "identifier": self.identifier,
            "name": self.name,
            "host": self.host,
        }

    async def config_for_identifier(self, identifier: str) -> BaseConfig:
        if identifier in self.discovered:
            return self.discovered[identifier]

        stored = self.state.get("devices", {}).get(identifier)
        if not isinstance(stored, dict):
            raise RuntimeError("that Apple TV is no longer available")
        return await self.discover_target(
            str(stored.get("host") or stored.get("address") or ""),
            str(stored.get("name") or ""),
        )

    async def switch_device(self, identifier: str) -> None:
        if identifier == self.identifier and self.connected:
            emit("switched", **self.active_device())
            return

        config = await self.config_for_identifier(identifier)
        if not self.is_paired(config):
            raise RuntimeError(f"{config.name} is not paired")

        previous = self.config
        await self.close_connection()
        self.config = config
        try:
            await self.connect()
        except Exception:
            self.config = previous
            if previous is not None:
                await self.connect()
            raise

        self.remember_device(config)
        emit("switched", **self.active_device())

    async def start_pairing(self, identifier: str) -> None:
        await self.close_pairing()
        config = await self.config_for_identifier(identifier)
        try:
            self.pairing = await pyatv.pair(
                config,
                Protocol.Companion,
                self.loop,
                storage=self.storage,
            )
            self.pairing_config = config
            await self.pairing.begin()
        except Exception:
            await self.close_pairing()
            raise
        emit(
            "pairing-pin",
            identifier=identifier,
            name=config.name,
            deviceProvidesPin=self.pairing.device_provides_pin,
        )

    async def finish_pairing(self, pin: str) -> None:
        if self.pairing is None or self.pairing_config is None:
            raise RuntimeError("pairing has not been started")
        if not re.fullmatch(r"\d{4}", pin):
            raise ValueError("enter the four-digit code shown on the Apple TV")

        pairing = self.pairing
        config = self.pairing_config
        try:
            pairing.pin(int(pin))
            await pairing.finish()
            if not pairing.has_paired:
                raise RuntimeError("the Apple TV did not accept that code")
            await self.storage.save()
        finally:
            await self.close_pairing()

        identifier = str(config.identifier or config.address)
        self.discovered[identifier] = config
        await self.switch_device(identifier)
        emit("paired", **self.active_device())

    async def handle_request(self, request: dict[str, Any]) -> None:
        operation = str(request.get("op", ""))
        if operation == "discover":
            emit("devices", devices=await self.scan_devices())
            return
        if operation == "switch":
            await self.switch_device(str(request.get("identifier", "")))
            return
        if operation == "pair-start":
            await self.start_pairing(str(request.get("identifier", "")))
            return
        if operation == "pair-finish":
            await self.finish_pairing(str(request.get("pin", "")))
            return
        if operation == "pair-cancel":
            await self.close_pairing()
            emit("pairing-cancelled")
            return
        raise ValueError(f"unknown operation: {operation}")

    async def dispatch_connected(self, action: str) -> str:
        assert self.atv is not None

        if action in REMOTE_ACTIONS:
            await getattr(self.atv.remote_control, REMOTE_ACTIONS[action])()
            return ""
        if action == "home":
            await self.atv.remote_control.menu(InputAction.Hold)
            return ""
        if action == "volume-down":
            await self.atv.remote_control.volume_down()
            return ""
        if action == "volume-up":
            await self.atv.remote_control.volume_up()
            return ""
        if action == "wake":
            await self.atv.power.turn_on()
            return ""
        if action == "sleep":
            await self.atv.power.turn_off()
            return ""
        if action == "status":
            return str(self.atv.power.power_state)
        raise ValueError(f"unknown action: {action}")

    async def dispatch(self, action: str) -> str:
        await self.connect()
        try:
            return await self.dispatch_connected(action)
        except exceptions.CommandError:
            # tvOS can keep rejecting a superseded controller even after an
            # in-process reconnect. The run loop exits cleanly so Quickshell
            # can launch a genuinely fresh controller and replay the action.
            await self.close_connection()
            raise StaleSessionError(action)
        except (
            exceptions.BlockedStateError,
            exceptions.ConnectionFailedError,
            exceptions.ConnectionLostError,
            exceptions.InvalidStateError,
            OSError,
        ):
            # Rebuild once after an explicit connection-state failure.
            await self.close_connection()
            await self.connect()
            return await self.dispatch_connected(action)

    async def run(self) -> None:
        try:
            await self.start()
            emit(
                "ready",
                status=str(self.atv.power.power_state) if self.atv else "",
                **self.active_device(),
            )
        except Exception as error:
            emit("error", action="connect", message=str(error))

        while True:
            line = await asyncio.to_thread(sys.stdin.readline)
            if not line:
                break

            raw_command = line.strip()
            if not raw_command:
                continue
            if raw_command == "quit":
                break

            started = time.monotonic()
            try:
                if raw_command.startswith("{"):
                    request = json.loads(raw_command)
                    await self.handle_request(request)
                    continue

                result = await self.dispatch(raw_command)
                emit(
                    "result",
                    action=raw_command,
                    result=result,
                    elapsedMs=round((time.monotonic() - started) * 1000, 1),
                )
            except StaleSessionError:
                emit("restarting", action=raw_command)
                # Let tvOS release its controller-arbitration state before the
                # shell launches a fresh persistent backend.
                await asyncio.sleep(3)
                break
            except Exception as error:
                if str(error) == "Command _hidC failed":
                    emit("restarting", action=raw_command)
                    await asyncio.sleep(3)
                    break
                # A rejected HID command is transient and does not mean the
                # Companion socket died. ConnectionListener owns connection
                # state so the next key can use the existing session instead
                # of paying for a full reconnect.
                action = raw_command
                if raw_command.startswith("{"):
                    try:
                        action = str(json.loads(raw_command).get("op", "request"))
                    except json.JSONDecodeError:
                        action = "request"
                emit(
                    "error",
                    action=action,
                    message=str(error),
                    connected=self.connected,
                )


async def async_main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", required=True)
    parser.add_argument("--name", required=True)
    args = parser.parse_args()

    session = RemoteSession(args.host, args.name)
    try:
        await session.run()
    finally:
        await session.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(asyncio.run(async_main()))
