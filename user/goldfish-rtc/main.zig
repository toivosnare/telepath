const std = @import("std");
const libt = @import("libt");
const service = libt.service;
const Channel = service.Channel;
const RtcDriver = service.RtcDriver;

pub const std_options = libt.std_options;

comptime {
    _ = libt;
}

extern var rtc: GoldfishRtc;
extern var serial: service.SerialDriver;
extern var client: Client;

const GoldfishRtc = extern struct {
    time_low: u32,
    time_high: u32,
    alarm_low: u32,
    alarm_high: u32,
    irq_enabled: u32,
    clear_alarm: u32,
    alarm_status: u32,
    clear_interrupt: u32,

    pub fn read(self: *const volatile GoldfishRtc) u64 {
        const low = self.time_low;
        const high = self.time_high;
        return (@as(u64, @intCast(high)) << 32) | low;
    }
};

const Client = extern struct {
    request: Channel(RtcDriver.Request, RtcDriver.channel_capacity, .receive),
    response: Channel(RtcDriver.Response, RtcDriver.channel_capacity, .transmit),
};

pub fn main() !void {
    var tx_writer = serial.tx.writer(&.{});
    const writer = &tx_writer.interface;
    try writer.writeAll("Initializing goldfish-rtc driver.\n");

    const goldfish: *volatile GoldfishRtc = &rtc;

    while (true) {
        const request = client.request.read();
        const payload: RtcDriver.Response.Payload = switch (request.op) {
            .timestamp => .{ .timestamp = timestamp(goldfish) },
            .date_time => .{ .date_time = dateTime(goldfish) },
        };
        client.response.write(.{
            .token = request.token,
            .op = request.op,
            .payload = payload,
        });
    }
}

fn timestamp(goldfish: *volatile GoldfishRtc) RtcDriver.Response.Timestamp {
    return goldfish.read();
}

fn dateTime(goldfish: *volatile GoldfishRtc) RtcDriver.Response.DateTime {
    const epoch_seconds: std.time.epoch.EpochSeconds = .{ .secs = goldfish.read() / std.time.ns_per_s };
    const epoch_day = epoch_seconds.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    return .{
        .year = year_day.year,
        .month = month_day.month.numeric(),
        .day = month_day.day_index + 1,
        .hours = day_seconds.getHoursIntoDay(),
        .minutes = day_seconds.getMinutesIntoHour(),
        .seconds = day_seconds.getSecondsIntoMinute(),
    };
}
