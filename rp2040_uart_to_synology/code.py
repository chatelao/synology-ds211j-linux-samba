import board
import busio
import usb_cdc

uart = busio.UART(board.GP0, board.GP1, baudrate=115200, timeout=0)
serial = usb_cdc.data

while True:
    if uart.in_waiting:
        data = uart.read(uart.in_waiting)
        if data:
            serial.write(data)
    if serial and serial.in_waiting:
        data = serial.read(serial.in_waiting)
        if data:
            uart.write(data)
