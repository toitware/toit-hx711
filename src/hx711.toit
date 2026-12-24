// Copyright (C) 2021 Toitware ApS.  All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import gpio
import uart

/**
Driver for the HX711 Analog-to-Digital converter.
*/

/**
An argument to the constructor of $Hx711.
Valid instances are $Hx711.CHANNEL-A-GAIN-128, $Hx711.CHANNEL-B-GAIN-32, or
  $Hx711.CHANNEL-A-GAIN-64.
*/
class Hx711Input:
  pulses/int

  constructor.private_ .pulses:

/**
Driver for the HX711 Analog-to-Digital converter.
Uses a UART to form the correct shaped pulses.
This driver does not currently support power-down mode for the chip.
*/
class Hx711:
  data_/gpio.Pin := ?
  uart-port_/uart.Port := ?
  input_/Hx711Input? := null
  // GPIO pins the driver created itself (from an integer argument) and must
  // therefore close again. Empty when the caller passed a (deprecated) gpio.Pin.
  created-pins_ /List := []

  /// Read from channel A with a gain of 128.
  static CHANNEL-A-GAIN-128/Hx711Input ::= Hx711Input.private_ 25
  /// Read from channel B with a gain of 32.
  static CHANNEL-B-GAIN-32/Hx711Input  ::= Hx711Input.private_ 26
  /// Read from channel A with a gain of 64.
  static CHANNEL-A-GAIN-64/Hx711Input  ::= Hx711Input.private_ 27

  /**
  The $clock pin is used as an output pin, connected to the UART hardware.
  The $data pin is used as an input GPIO pin.

  The pins are GPIO numbers. Passing a $gpio.Pin is deprecated; provide the integer
    GPIO number instead.
  */
  // __TYPE-MIGRATION__ clock: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ clock: int
  // __TYPE-MIGRATION__ data: gpio.Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ data: int
  constructor --clock/any --data/any:
    if data is int:
      data_ = gpio.Pin data --input
      created-pins_.add data_
    else:
      data_ = data as gpio.Pin
      data_.configure --input
    uart-port_ = uart.Port
      --tx=clock
      --rx=null
      // This common baud rate gives an 8.6us pulse for each start bit, which is
      // in the range of 0.1us to 50us that the HX711 requires.
      --baud-rate=115200
      // We want the idle state to be low and the start bit to be high.
      --invert-tx=true

  /**
  Closes the driver and releases the associated resources.

  Closes the UART port (and thus the clock pin) as well as any GPIO pin the
    driver created itself. Pins that were passed in as a (deprecated) $gpio.Pin
    are not closed.
  */
  close -> none:
    uart-port_.close
    created-pins_.do: it.close
    created-pins_ = []

  // The actual pattern on the UART TX pin will be a start bit (high,
  // 8.6us), eight data bits (low, since the TX pin is inverted) and a stop bit
  // (low).
  SINGLE-PULSE_ := #[0xff]

  /**
  Returns a value between -1.0 and 1.0.
  May also return -Infinity or Infinity if the measurement is out of range.
  For $input pass $Hx711.CHANNEL-A-GAIN-128, $Hx711.CHANNEL-B-GAIN-32, or
    $Hx711.CHANNEL-A-GAIN-64.
  */
  get input/Hx711Input -> float:
    writer := uart-port_.out
    if input_ != input:
      // If the input setting is wrong we do a dummy read to set the input
      // correctly.
      data_.wait-for 0
      input.pulses.repeat:
        writer.write SINGLE-PULSE_
        sleep --ms=1
      input_ = input

    // Wait for a sample to be ready.
    data_.wait-for 0

    measurement := 0

    24.repeat:
      writer.write SINGLE-PULSE_
      sleep --ms=1
      measurement <<= 1
      bit := data_.get
      measurement |= bit

    // The number of pulses (25 to 27) determines the input setting of the next
    // reading.
    (input_.pulses - 24).repeat:
      writer.write SINGLE-PULSE_
      sleep --ms=1

    if measurement == 0x7f_ffff: return float.INFINITY
    if measurement == 0x80_0000: return -float.INFINITY
    if measurement < 0x80_0000: return measurement.to-float / 0x80_0000
    return (measurement - 0x100_0000).to-float / 0x80_0000

  /**
  Takes 10 samples, discarding infinities unless there are a lot of
    infinities, in which case it returns positive or negative infinity.
  Discards outliers using the method of removing elements that are further
    from the mean than 1.5 interquartile ranges.  Returns the mean of the
    non-discarded samples.
  For $input pass $Hx711.CHANNEL-A-GAIN-128, $Hx711.CHANNEL-B-GAIN-32, or
    $Hx711.CHANNEL-A-GAIN-64.
  */
  average-of-10 input/Hx711Input -> num:
    while true:
      infinities := 0
      samples := []
      while samples.size < 10:
        measurement := get input
        if -float.INFINITY < measurement < float.INFINITY:
          samples.add measurement
        else:
          infinities++
          if infinities > 20: return measurement
          samples = []
      while true:
        assert: samples.size >= 2
        new-samples := remove-outlier_ samples
        if new-samples.size == samples.size:
          return mean_ samples
        samples = new-samples

  median_ l/List:
    if l.size == 0: throw "Too few data points"
    sorted := l.sort
    if sorted.size & 1 == 0:
      // Even number of elements.  Eg. if there are 6 then take the average of
      // sorted[2] and sorted[3].
      return (sorted[sorted.size / 2 - 1] + sorted[sorted.size / 2]) / 2.0
    else:
      // Odd number of elements.  Eg. if there are 3 then return sorted[1].
      return sorted[(sorted.size - 1) / 2]

  interquartile-range_ l/List:
    if l.size < 2: throw "Too few data points"
    sorted := l.sort
    s := sorted.size
    if s & 1 == 0:
      // Even number of elements.
      q1 := median_ sorted[..s / 2]
      q3 := median_ sorted[s / 2..]
      return q3 - q1
    else:
      // Odd number of elements.
      q1 := median_ sorted[..(s - 1) / 2]
      q3 := median_ sorted[(s + 1) / 2..]
      return q3 - q1

  mean_ l/List:
    mean := (l.reduce: | a b | a + b) / l.size
    return mean

  /**
  Removes the element that is furthest from the mean, if it is further away
    than 1.5 interquartile ranges.
  */
  remove-outlier_ l/List -> List:
    iqr := interquartile-range_ l
    mn := mean_ l
    furthest := 0
    furthest-difference := 0.0
    l.size.repeat:
      difference := (l[it] - mn).abs
      if difference > furthest-difference:
        furthest = it
        furthest-difference = difference
    // An outlier also moves the mean away from the good elements, so only the
    // element that is furthest away can be removed safely.
    if furthest-difference <= 1.5 * iqr: return l
    return l[..furthest] + l[furthest + 1..]
